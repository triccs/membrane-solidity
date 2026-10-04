'use strict';
/* ============================================================================
   WORLDS — the campaign / community / Inverted-Ghost / bracket surfaces
   (2026-09-28). Loaded after ui/app.js in BOTH builds and shares its globals
   (RPC, SEL, $, el, esc, toast, showModal, closeModal, sendTx, payUsdc,
   fillUsdcCost, fmtUsdc, playReplay, chGetLastRace, ...). Every read/write goes
   through the same RPC surface (ui/rpc.js on chain, demo/net-local.js +
   demo/net-campaign.js in the demo), so the demo and the on-chain game stay
   one UI.

   Surfaces wired here:
     - Treasury Monday pot (weekly yield split by Monday daily finishers)
     - WorldCampaign W1..W6: world list, bud from pet / certified bud, the
       9-slot board (cheap rebirth, ceremonial save), rungs, free Trial,
       certification, MirrorChapter (M5 flash cards), WorldLoops dailies +
       world ghost, lineage tree
     - WorldRegistry / CommunityCampaign / CommunityLoops: community worlds
     - InvertedGhost: post / enter / pot / leaderboards / claim
     - WagerEscrow brackets (rendered inside the Arena tab)
   ========================================================================== */

const CSEL = {
  // ---- WorldCampaign (RPC.addr.worldCampaign): the evolution tree ----
  wcWorldCount: '7bb66481', wcWorldInfo: 'dd00e072', wcWorldMode: 'ecbc94c9', wcWorldRules: 'a4958b4d',
  wcBudInfo: 'ee987db1', wcBudGeneration: '725f8157', wcBudCarId: '40d95903', wcBudFee: '82138247',
  wcBudFromPet: 'd382f0c3', wcBudFromBud: '80b25727', wcDeleteBud: '80012326',
  wcTrain: 'e540548b', wcTrial: '72b6c4e3', wcTrialBar: 'a773494e',
  // the PROBE-GATED CURRICULUM (owner rulings 2026-09-30)
  wcGateInfo: 'cc6cf5c7', wcRungState: '345636b0', wcProbe: '43bd1609', wcTrialPoolOf: '45aef2f5',
  // the Trial lock, lineage retention, the stop rule, allowed sources (owner rulings 2026-10-02)
  wcLineageOf: '89f176ca', wcRetain: '75c8ebb2',
  // ---- MirrorChapter (RPC.addr.mirrorChapter): M5 flash cards ----
  mcCount: 'a9d1225c', mcInfo: '9cfe903b', mcWorld: 'aacaf6a0', mcRaces: 'c89d04e6', mcPassed: '8b789171',
  mcTrain: '16c1f932', mcPass: '5d9c2efe',
  // ---- WorldLoops (RPC.addr.worldLoops): per-world daily + wagerable ghost ----
  wlToday: 'b74e452b', wlDailyReward: '87fbee32', wlDailyLive: '025ff433', wlDailyClaimed: '345f700d',
  wlClaimDaily: '0fa4de56', wlGhost: 'bc7f8176', wlGhostLive: 'fc16ca57',
  // the solo daily's SKILL TARGET (2026-10-04): a time multiple (racing) / an event minimum
  wlDailyTarget: '1418f065', wlDailyTargetOf: '56ad1e03',
  // the TRIAL-TRACK ghost wager (owner rulings 2026-10-03: the daily wager's model)
  wlChallenge: '6fc6c04d', wlSettle: '04f90786', wlGhostCommits: '755848d2', wlGhostWagered: '383a1943',
  wlWins: '3c1d37c3', wlLosses: 'e1d976f0',
  // the DAILY GHOST WAGER (owner rulings 2026-09-29 + 2026-10-03)
  wlCommitWager: '26b622d1', wlSettleWager: 'b5e0b97b', wlWagers: '8115d867', wlWagered: 'a3734eca',
  wlWagerMaxStake: '2a91fa93',
  // ---- engine / tokens ----
  brainKind: 'acbcc6f0', bytesApprove: '095ea7b3', bytesAllowance: 'dd62ed3e',
};
// WorldCampaign.Gate (probeRaces, reviewRaces, probeEps, rehearseEvery, probeMultBps, alphaAfterPpm)
const GATE_T = 'tuple(uint8,uint8,uint8,uint8,uint16,uint32)';
// WorldCampaign.lineageOf -> (lineage, retained, priorEvery, retainRaces, sources, trialOpen, sinceProbe)
const LINEAGE_T = ['uint64', 'uint64', 'uint8', 'uint8', 'uint64', 'bool', 'uint16'];
const PROBE_DUE = 16;   // WorldCampaign.PROBE_DUE: the stop rule
// WorldCampaign / MirrorChapter / WorldLoops events (topic0 = cast keccak of the signature)
const TOPIC = {
  budded: '0x551567564a1bb458232c18a78ced7f2cf158fbe3d1121e1bca40021bd73da1aa',        // Budded(address,uint32,uint8,uint256,uint256,bool)
  trial: '0x5078e59b17c7cdd1e20bfa790e59af21c9ef36129bfb58dee06d089aee2938c8',         // Trial(address,uint32,uint8,uint32,bool)
  probe: '0xf46d7d5785e431d285210d9c19dbbf8042e6577f73eed1e8b1c797fe0146c318',         // Probe(address,uint32,uint8,uint256,bool,bool,uint16[],uint16[])
  retain: '0xa38c6ef409521da036fa22421534d02cbcebb9a1b32db50df824a902705cd13d',        // Retain(address,uint32,uint8,uint32,bool,bool,uint16[],uint16[])
  dailyRun: '0xceabae86fa4fe0d2791518ca3aaba1c0efd943f73bb8132acd5095930b8e5dac',      // DailyRun(address,uint32,uint8,uint32,uint256,bool,uint16,bool)
  dailyTimed: '0x55bdc7295087450f4d5079e8d4248e14adfee5697a043f1149c00200dd97f6e5',    // DailyTimed(address,uint32,uint32,uint16,uint16)
  ghostSettled: '0xccf0544709ee4b2af0c195ce51aef269e3760ccdf2f1b47ce9cf51dfac598b4e',  // WorldGhostSettled(address,uint32,uint32,uint256,bool,uint256,uint32,bool)
  chapterPassed: '0x565dd9f185d27a54c408363dc898e0ce9baad3fae09aadcb2c625ad7cf5b41d5', // ChapterPassed(...)
  wagerSettled: '0x3556020012ceeb7a9837d66fb1e85d17f8f14cbeeb271a2b08859a22410c243b',  // DailyWagerSettled(address,uint32,uint32,uint256,bool,uint256,uint32,bool)
};
// WorldLoops.Wager (both wagers): pending, worldId, day, targetBlock, maxTicks, stake, ghostId, frozenId, track
const WAGER_T = ['bool', 'uint32', 'uint32', 'uint64', 'uint16', 'uint256', 'uint256', 'uint256', 'uint256'];
// WorldLoops.WAGER_MIN_STAKE / WAGER_WIN_MULT: double-or-nothing, max stake = wagerMaxStake(world) = the daily reward
const WAGER_MIN = 1, WAGER_WIN_MULT = 2n;
const BLOCKHASH_WINDOW = 256;   // settle within 256 blocks of the seed block, or the wager is forfeited
const MODE_T = 'tuple(uint8,uint8,int16,bool,int16,int16,int16,bool,uint8,uint8,bool,bytes,bool,int16,bool,uint16)';
const WC = () => RPC.addr.worldCampaign;
const MC = () => RPC.addr.mirrorChapter;
const WL = () => RPC.addr.worldLoops;

// ------------------------------------------------------------ small helpers
const nowChain = () => Math.floor(Date.now() / 1000 - (typeof clockOffset === 'number' ? clockOffset : 0));
const shortAddr = (a) => a ? String(a).slice(0, 6) + '…' + String(a).slice(-4) : '—';
const shortId = (x) => { const h = BigInt(x || 0).toString(16); return '0x' + (h.length > 8 ? h.slice(0, 4) + '…' + h.slice(-4) : h); };
const isMe = (a) => a && RPC.from && String(a).toLowerCase() === String(RPC.from).toLowerCase();
const topicAddr = (a) => '0x' + String(a).slice(2).toLowerCase().padStart(64, '0');
const topicNum = (n) => '0x' + BigInt(n).toString(16).padStart(64, '0');
async function getLogs(address, topics) {
  try { return (await RPC.rpc('eth_getLogs', [{ address, fromBlock: '0x0', toBlock: 'latest', topics }])) || []; }
  catch (e) { return []; }
}

// ============================================================ Monday pot
// Treasury: fees accrue as protocol-owned liquidity; harvested yield lands in
// `unassigned` and is split per WEEK among that week's Monday (UTC) daily
// finishers (WorldLoops.claimDaily records an entry per bud carId per week).
// A week closes lazily once its Monday ends; each entry pulls its share.
async function mondayPotState() {
  const T = TREASURY(); if (!T) return null;
  const now = nowChain();
  const r = {};
  const one = async (sel, types, args, ret) => (await RPC.call(T, sel, types, args, ret))[0];
  r.week = await one(SEL.trWeekOf, ['uint256'], [now], ['uint']);
  r.isMonday = await one(SEL.trIsMonday, ['uint256'], [now], ['bool']);
  r.unassigned = await one(SEL.trUnassigned, [], [], ['uint256big']);
  r.sink = await one(SEL.trSink, [], [], ['address']);
  const wk = await RPC.call(T, SEL.trWeekInfo, ['uint32'], [r.week], ['uint', 'bool', 'uint256big']);
  r.entrants = wk[0];
  r.mondayEnd = await one(SEL.trMondayEnd, ['uint32'], [r.week], ['uint']);
  // my entries (MondayEntry has payee as topic3)
  const logs = await getLogs(T, [MONDAY_ENTRY_TOPIC, null, null, topicAddr(RPC.from)]);
  r.mine = [];
  for (const lg of logs) {
    const w = Number(BigInt(lg.topics[1])), carId = BigInt(lg.topics[2]);
    const info = await RPC.call(T, SEL.trWeekInfo, ['uint32'], [w], ['uint', 'bool', 'uint256big']);
    const claimed = (await RPC.call(T, SEL.trClaimed, ['uint32', 'uint256'], [w, carId], ['bool']))[0];
    const end = await one(SEL.trMondayEnd, ['uint32'], [w], ['uint']);
    r.mine.push({ week: w, carId, entrants: info[0], closed: info[1], share: info[2], claimed, end });
  }
  r.now = now;
  return r;
}
async function renderMondayPot(host) {
  if (!TREASURY()) { host.innerHTML = ''; return; }
  let st;
  try { st = await mondayPotState(); } catch (e) { host.innerHTML = `<div class="card mpCard"><div class="rec">Monday pot unavailable: ${esc(e.message)}</div></div>`; return; }
  const secsToMondayEnd = st.mondayEnd - st.now;
  const whenTxt = st.isMonday ? `<b style="color:var(--mint)">It's Monday (UTC)</b>: every bud that finishes a world daily today enters this week's pot.`
    : `Next entry window: <b>Monday (UTC)</b>. Finish any world daily on a Monday to enter that week's pot (one entry per bud).`;
  const rows = st.mine.slice().reverse().map(m => {
    const ended = st.now >= m.end;
    const projected = m.closed ? m.share : (m.entrants ? st.unassigned / BigInt(m.entrants) : 0n);
    const bud = CAMP.budNameOf(m.carId);
    let act;
    if (m.claimed) act = `<span class="chipTag ok">claimed</span>`;
    else if (!ended) act = `<span class="chipTag">opens ${new Date(m.end * 1000).toUTCString().slice(0, 16)}</span>`;
    else act = `<button class="btn mint small" data-mpclaim="${m.week}:${m.carId}">Claim ${fmtUsdc(projected)} USDC</button>`;
    return `<div class="rewardLine"><span>Week ${m.week} · ${esc(bud)} <span class="rec" style="color:var(--ink-dim)">(${m.entrants} ${m.entrants === 1 ? 'finisher' : 'finishers'}${m.closed ? ` · share ${fmtUsdc(m.share)}` : ''})</span></span>${act}</div>`;
  }).join('');
  host.innerHTML = `<div class="card mpCard">
    <div class="mpHd"><div class="bossMedal" style="border-color:var(--mint)">💵</div>
      <div style="flex:1;min-width:0"><b style="font-size:16px">Monday pot</b>
        <div class="rec" style="color:var(--ink-dim);font-size:12.5px;line-height:1.45">Every USDC fee lands in the Treasury. Its <b>yield</b> is split each week among that week's Monday daily finishers.</div></div>
      <div style="text-align:right"><div class="stat"><span class="k">Weekly pot</span><span class="v" style="color:var(--mint)">${fmtUsdc(st.unassigned)}</span><span class="rec" style="font-size:11px;color:var(--ink-dim)">USDC · week ${st.week}</span></div></div>
    </div>
    <div class="rec" style="font-size:12.5px;color:var(--ink-dim);margin-top:8px">${whenTxt} This week: <b>${st.entrants}</b> ${st.entrants === 1 ? 'entry' : 'entries'}.
      ${/^0x0+$/.test(st.sink) ? ` <span title="treasury.setSink is SET-ONCE and deliberately unset until the Membrane Transmuter is live; until then fees accrue and harvestYield has nothing to harvest.">Yield sink not live yet, so the pot only grows once it is wired.</span>` : ''}</div>
    ${rows ? `<div class="sectionTitle" style="margin:12px 0 4px">Your entries</div>${rows}` : `<div class="rec" style="font-size:12px;color:var(--ink-dim);margin-top:8px">You have no Monday entries yet.</div>`}
  </div>`;
  host.querySelectorAll('[data-mpclaim]').forEach(b => b.onclick = async () => {
    const [w, c] = b.dataset.mpclaim.split(':');
    b.disabled = true;
    try {
      await sendTx('claim', SEL.trClaim, ['uint32', 'uint256'], [Number(w), BigInt(c)], TREASURY());
      SND.fanfare(); toast(`💵 Monday pot share claimed for week ${w}.`);
      renderUsdcPill();
    } catch (e) { b.disabled = false; }
    renderMondayPot(host);
  });
}

// ============================================================ the tab shell
const CAMP = {
  view: (() => { try { return localStorage.getItem('pgp-worlds-view') || 'campaign'; } catch (e) { return 'campaign'; } })(),
  budNames: new Map(),   // carId(string) -> "W1 slot 3"
  budNameOf(carId) { return this.budNames.get(BigInt(carId).toString()) || `bud ${shortId(carId)}`; },
};
const WORLD_VIEWS = [
  ['campaign', '🗺 Campaign'], ['community', '🌐 Community'], ['ig', '👻 Inverted Ghost'], ['lineage', '🌳 Lineage'],
];
async function renderWorlds() {
  const wrap = $('worldsPanel'); if (!wrap) return;
  if (!wrap.dataset.built) {
    wrap.dataset.built = '1';
    wrap.innerHTML = `<div id="mondayPot"></div>
      <div class="wNav" id="worldsNav">${WORLD_VIEWS.map(([k, l]) => `<button class="tool" data-wv="${k}">${l}</button>`).join('')}</div>
      <div id="worldsBody"></div>`;
    wrap.querySelectorAll('[data-wv]').forEach(b => b.onclick = () => {
      SND.click(); CAMP.view = b.dataset.wv;
      try { localStorage.setItem('pgp-worlds-view', CAMP.view); } catch (e) {}
      renderWorldsBody();
    });
  }
  // the pot lists entries by bud name, which the campaign load resolves
  if (!$('mondayPot').innerHTML) $('mondayPot').innerHTML = `<div class="card mpCard"><div class="rec" style="color:var(--ink-dim)">💵 Reading the Monday pot…</div></div>`;
  await renderWorldsBody();
  if (!CAMP.data && WC()) { try { await loadCampaign(); } catch (e) {} }
  await renderMondayPot($('mondayPot'));
}
async function renderWorldsBody() {
  document.querySelectorAll('#worldsNav [data-wv]').forEach(b => b.classList.toggle('on', b.dataset.wv === CAMP.view));
  const body = $('worldsBody'); if (!body) return;
  const fn = { campaign: window.renderCampaignView, community: window.renderCommunityView,
               ig: window.renderIGView, lineage: window.renderLineageView }[CAMP.view];
  if (typeof fn !== 'function') { body.innerHTML = `<div class="card" style="padding:16px"><div class="rec">Coming in this build.</div></div>`; return; }
  try { await fn(body); }
  catch (e) { console.warn(e); body.innerHTML = `<div class="card" style="padding:16px"><div class="rec">⚠️ ${esc(e.message)}</div></div>`; }
}

// ============================================================ shared decode
/// Decode a log's non-indexed data. The demo backend hands logs back with the
/// fields PRE-DECODED on `args` (same convention as its RaceReplay/stud logs);
/// on chain we ABI-decode `data`.
function logArgs(lg, types) { return lg.args ? lg.args : RPC.abi.decode(types, lg.data); }
function receiptLogs(rec, topic) { return ((rec && rec.logs) || []).filter(l => l.topics && String(l.topics[0]).toLowerCase() === topic); }
const blockOf = (lg) => typeof lg.blockNumber === 'number' ? lg.blockNumber : parseInt(lg.blockNumber || '0', 16) || 0;
/// RPC.call as a guaranteed promise (the demo backend answers synchronously).
async function rcall(to, sel, types, args, ret) { return RPC.call(to, sel, types, args, ret); }
async function call1(to, sel, types, args, ret) { return (await RPC.call(to, sel, types, args, [ret]))[0]; }
function modeOf(m) {   // positional ModeSpec tuple -> named
  return { winCondition: m[0], carHp: m[1], smashReward: m[2], smashTeam: m[3], hitReward: m[4], hitPenalty: m[5],
    harvestReward: m[6], harvestTeam: m[7], ripenTicks: m[8], winEventClass: m[9], winEventTeam: m[10],
    tileClasses: m[11], carryEnabled: m[12], deliverReward: m[13], deliverTeam: m[14], rulesVersion: m[15] };
}
const MODE_NAMES = ['FINISH_ORDER', 'ELIMINATION', 'EVENT_COUNT'];
const EVENT_NOUN = ['smashes', 'hits', 'harvests', 'deliveries'];
function modeBadge(mode) {
  const w = mode ? mode.winCondition : 0;
  const tip = w === 2 ? `Scored by ${EVENT_NOUN[mode.winEventClass] || 'events'} at the tick budget${mode.winEventTeam ? ' (team sum)' : ''}: MORE is better.`
    : w === 1 ? `Deathmatch: last car alive (${mode.carHp} HP).` : 'Racing: finish order / finish time, fewer steps is better.';
  return `<span class="modeBadge m${w}" title="${esc(tip)}">${MODE_NAMES[w] || '?'}</span>`;
}
/// A per-race bar in words: racing -> "within 1.50× the draw's best time"; EVENT_COUNT
/// (W5 / W6, 2026-10-03) -> "with ≥ 2 harvests" (the gate's / pool's per-race minimum).
function raceBarText(w, mult, digits = 2) {
  const ev = w.mode && w.mode.winCondition === 2;
  return ev ? `with <b>≥ ${mult}</b> ${EVENT_NOUN[w.mode.winEventClass] || 'events'}` : `within <b>${(mult / 10000).toFixed(digits)}×</b> the draw's best time`;
}
/// "8 races · mean ≤ 65.0 steps" / "mean ≥ 1.2 deliveries" — the Trial protocol line.
function trialLine(w) {
  if (w.pool) return `Trial: 8 fresh draws from a pool of ${w.pool.draws} never-trained tracks, <b>≥ ${w.pool.need} of 8</b> ${raceBarText(w, w.pool.mult)}`;
  const ev = w.mode && w.mode.winCondition === 2;
  const bar = (w.bar / 10).toFixed(1);
  return ev ? `Trial: 8 races, mean <b>≥ ${bar}</b> ${EVENT_NOUN[w.mode.winEventClass] || 'events'} per race${w.maxTicks ? ` in ${w.maxTicks} ticks` : ''}`
    : `Trial: 8 races at race nerves, mean <b>≤ ${bar}</b> steps (a DNF scores ${w.dnf})`;
}
function passes(w, meanX10) { if (w.pool) return false; return w.mode && w.mode.winCondition === 2 ? meanX10 >= w.bar : meanX10 <= w.bar; }
/// Gated worlds: a bud's rung status — 'grad' (probe passed: locked), 'open'
/// (prerequisites graduated: trainable), 'lock' (a prerequisite is missing).
function rungStatus(b, i) {
  if (!b || b.graduated === undefined) return 'open';
  if ((b.graduated >> i) & 1) return 'grad';
  return (b.trainable >> i) & 1 ? 'open' : 'lock';
}
/// Lineage worlds (bit w) of a bud as world ids.
function bitsOf(mask) { const o = []; for (let i = 0; i < 64 && mask; i++) if (Math.floor(mask / 2 ** i) % 2) o.push(i); return o; }
/// What still blocks a gated world's Trial (owner ruling 2026-10-02 #2/#3):
/// ungraduated rungs, then lineage worlds the bud has not retained.
function trialMissing(w, b) {
  if (!w.gate || !b || b.trialOpen !== false) return [];
  const out = [];
  w.rungs.forEach((_, i) => { if (!((b.graduated >> i) & 1)) out.push(`graduate R${i + 1}`); });
  if (w.retainRaces) bitsOf(b.lineage || 0).forEach(x => { if (!bitsOf(b.retained || 0).includes(x)) out.push(`retain ${wName(x)}`); });
  return out;
}
const probeDue = (w, b) => !!(w.gate && b && b.sinceProbe >= PROBE_DUE);
function allGraduated(w, b) { return !!(w.gate && b && b.graduated !== undefined && b.graduated === (1 << w.rungs.length) - 1); }
/// The lowest rung the bud may train (gated worlds), else the picked one.
function autoRung(w, b) {
  if (!w.gate || !b || b.graduated === undefined) return CAMP.rung[w.id] || 0;
  const cur = CAMP.rung[w.id];
  if (cur !== undefined && rungStatus(b, cur) === 'open') return cur;
  for (let i = 0; i < w.rungs.length; i++) if (rungStatus(b, i) === 'open') return i;
  return cur || 0;
}
/// Trial bar gauge: the bar marker + the best score so far (fill).
function trialGauge(w, best) {
  const ev = w.mode && w.mode.winCondition === 2;
  const span = ev ? Math.max(w.bar * 2, best || 0, 10) : w.dnf * 10;
  const barPct = Math.min(100, w.bar / span * 100);
  let fill = '';
  if (best !== null && best !== undefined) {
    const pct = Math.min(100, best / span * 100);
    fill = `<i style="left:0;width:${pct}%;${passes(w, best) ? '' : 'background:linear-gradient(90deg,#8a3b4a,var(--coral))'}"></i>`;
  }
  return `<div class="trialBar" title="${ev ? 'Higher is better' : 'Lower is better'}: bar ${(w.bar / 10).toFixed(1)}${best != null ? `, your best ${(best / 10).toFixed(1)}` : ''}">
    <span class="tbl">Trial bar ${(w.bar / 10).toFixed(1)}${best != null ? ` · best ${(best / 10).toFixed(1)}` : ''}</span>
    <span class="trk">${fill}<b style="left:${barPct}%"></b></span></div>`;
}

// ============================================================ campaign data
// Owner-registered worlds carry no on-chain name; these are the ruled names
// (RegisterWorlds.s.sol header / campaign-launch-runbook.md).
const WORLD_META = {
  1: { name: 'Movement', icon: '🏁', blurb: 'Ladders and junctions: the campaign entry world. Root buds straight from your pets.' },
  2: { name: 'Venturi', icon: '🌀', blurb: 'Line-spread rings: flow racing. Branch in from a certified Movement bud.' },
  3: { name: 'Jumping', icon: '🦘', blurb: 'Hurdle ladders: the JUMP verb (needs a jump-capable, kind-3 brain).' },
  4: { name: 'Shooting', icon: '🎯', blurb: 'Crate ladders and walls: the SHOOT verb (kind-3 brain).' },
  5: { name: 'Delivery', icon: '📦', blurb: 'CARRY on Movement-style tracks: take the lit lane to the item, then to the pad. Scored by deliveries; keeps Movement.' },
  6: { name: 'Farm', icon: '🌾', blurb: 'Plots in pockets beside Movement-style tracks: tend, step out, step back in to reap. Scored by harvests; keeps Movement.' },
};
const wName = (id) => (WORLD_META[id] ? `W${id} ${WORLD_META[id].name}` : `World ${id}`);
const slotName = (w, s) => `W${w}·S${Number(s) + 1}`;
const KIND_NAMES = { 0: 'tabular', 1: 'NN linear', 2: 'NN', 3: 'NN + verbs', 4: 'NN + dodge', 255: 'scripted' };

CAMP.sel = (() => { try { return Number(localStorage.getItem('pgp-world-sel')) || 1; } catch (e) { return 1; } })();
CAMP.slot = null;
CAMP.rung = {};
CAMP.last = {};   // `${w}:${s}` -> { what, text, replay: bool }

async function loadCampaign() {
  if (!WC()) return null;
  const me = RPC.from;
  const n = await call1(WC(), CSEL.wcWorldCount, [], [], 'uint32');
  const today = WL() ? await call1(WL(), CSEL.wlToday, [], [], 'uint32').catch(() => 0) : 0;
  const worlds = [];
  await Promise.all(Array.from({ length: n }, (_, i) => i + 1).map(async (w) => {
    const info = await RPC.call(WC(), CSEL.wcWorldInfo, ['uint32'], [w], ['uint256[]', 'uint256', 'bool', 'bool', 'uint32', 'uint16', 'uint16']);
    const [modeT] = await RPC.call(WC(), CSEL.wcWorldMode, ['uint32'], [w], [MODE_T]);
    const rules = await call1(WC(), CSEL.wcWorldRules, ['uint32'], [w], 'uint16').catch(() => 1);
    const buds = await Promise.all(Array.from({ length: 9 }, (_, s) =>
      rcall(WC(), CSEL.wcBudInfo, ['address', 'uint32', 'uint8'], [me, w, s], ['bool', 'bool', 'uint32', 'uint32', 'uint256'])
        .then(r => ({ slot: s, exists: r[0], certified: r[1], races: r[2], trials: r[3], carId: r[4] }))));
    const wd = { id: w, rungs: info[0].map(Number), trial: Number(info[1]), rootable: info[2], live: info[3],
      bar: info[4], dnf: info[5], maxTicks: info[6], mode: modeOf(modeT), rules, buds };
    // the probe-gated curriculum: rung locks / graduations per bud, the pooled Trial
    const gi = await rcall(WC(), CSEL.wcGateInfo, ['uint32'], [w], [GATE_T, 'uint256', 'uint16', 'uint8', 'uint8', 'uint16']).catch(() => null);
    if (gi && Number(gi[0][0]) > 0) {
      const g = gi[0];
      wd.gate = { probeRaces: Number(g[0]), reviewRaces: Number(g[1]), probeEps: Number(g[2]), rehearse: Number(g[3]),
        probeMult: Number(g[4]), alphaAfter: Number(g[5]) };
      await Promise.all(buds.filter(b => b.exists).map(async (b) => {
        const rs = await rcall(WC(), CSEL.wcRungState, ['address', 'uint32', 'uint8'], [me, w, b.slot], ['uint64', 'uint64', 'uint32']).catch(() => [0, 0, 0]);
        b.graduated = Number(rs[0]); b.trainable = Number(rs[1]); b.probes = Number(rs[2]);
      }));
    }
    // cumulative skill (lineage retention), the Trial lock and the stop rule
    const li0 = await rcall(WC(), CSEL.wcLineageOf, ['address', 'uint32', 'uint8'], [me, w, 0], LINEAGE_T).catch(() => null);
    if (li0) { wd.priorEvery = Number(li0[2]); wd.retainRaces = Number(li0[3]); wd.sources = Number(li0[4]); }
    await Promise.all(buds.filter(b => b.exists).map(async (b) => {
      const li = await rcall(WC(), CSEL.wcLineageOf, ['address', 'uint32', 'uint8'], [me, w, b.slot], LINEAGE_T).catch(() => null);
      if (li) { b.lineage = Number(li[0]); b.retained = Number(li[1]); b.trialOpen = !!li[5]; b.sinceProbe = Number(li[6]); }
    }));
    if (gi && Number(gi[1]) > 0) wd.pool = { draws: Number(gi[1]), mult: Number(gi[2]), need: Number(gi[3]) };
    if (gi) { wd.promoteTo = Number(gi[4]); wd.trainMask = Number(gi[5]); }
    if (WL()) {
      const [dl, dr, dc, gl, gid, gu] = await Promise.all([
        call1(WL(), CSEL.wlDailyLive, ['uint32'], [w], 'bool').catch(() => false),
        call1(WL(), CSEL.wlDailyReward, ['uint32'], [w], 'uint256big').catch(() => 0n),
        call1(WL(), CSEL.wlDailyClaimed, ['uint32', 'uint32', 'address'], [today, w, me], 'bool').catch(() => false),
        call1(WL(), CSEL.wlGhostLive, ['uint32'], [w], 'bool').catch(() => false),
        call1(WL(), CSEL.wlGhost, ['uint32'], [w], 'uint256big').catch(() => 0n),
        call1(WL(), CSEL.wlGhostWagered, ['uint32', 'uint32', 'address'], [today, w, me], 'bool').catch(() => false),
      ]);
      // dailies v2: the world's maze style + the daily ghost; the ghost race is
      // the separate BYTES wager (one attempt per wallet per world per day)
      const [spec, dg, wu, wmax, tgt] = await Promise.all([
        rcall(WL(), DSEL.wlMazeSpec, ['uint32'], [w], [DMSPEC_T]).then(r => mazeSpecObj(r[0])).catch(() => null),
        call1(WL(), DSEL.dailyGhostOf, ['uint32'], [w], 'uint256big').catch(() => 0n),
        call1(WL(), CSEL.wlWagered, ['uint32', 'uint32', 'address'], [today, w, me], 'bool').catch(() => false),
        call1(WL(), CSEL.wlWagerMaxStake, ['uint32'], [w], 'uint256big').catch(() => 0n),
        call1(WL(), CSEL.wlDailyTarget, ['uint32'], [w], 'uint32').catch(() => 0),
      ]);
      // the solo daily's skill target (2026-10-04): today's target ticks once the
      // first timed claim of the day computed the optimal time (0 = not yet)
      const target = Number(tgt || 0);
      const targetTicks = target && wd.mode.winCondition !== 2
        ? Number(await call1(WL(), CSEL.wlDailyTargetOf, ['uint32', 'uint32', 'uint16'], [w, today, target], 'uint32').catch(() => 0)) : 0;
      wd.daily = { live: dl, reward: dr, claimed: dc, track: wd.rungs.length ? wd.rungs[today % wd.rungs.length] : 0,
        rungIdx: wd.rungs.length ? today % wd.rungs.length : 0, spec, ghost: dg, wagered: wu, maxStake: Number(wmax), day: today,
        target, targetTicks };
      // the trial-track ghost wager: same model (max stake = the daily reward, one try a day, 2x stake)
      wd.ghost = { live: gl, carId: gid, wagered: gu, maxStake: Number(wmax) };
    }
    worlds[w - 1] = wd;
  }));
  // M5 chapters (MirrorChapter): which world each chapter is a rung of
  const chapters = [];
  if (MC()) {
    const nc = await call1(MC(), CSEL.mcCount, [], [], 'uint32').catch(() => 0);
    for (let c = 1; c <= nc; c++) {
      const info = await RPC.call(MC(), CSEL.mcInfo, ['uint32'], [c], ['uint256[]', 'uint256[]', 'uint32', 'bool', 'uint256']);
      const world = await call1(MC(), CSEL.mcWorld, ['uint32'], [c], 'uint32');
      chapters.push({ id: c, world, pairsA: info[0].map(Number), pairsB: info[1].map(Number), bar: info[2], live: info[3], evalIdx: info[4] });
    }
  }
  // history: Budded (lineage + rebirth parent) and Trial (score history) for this wallet
  const budded = (await getLogs(WC(), [TOPIC.budded, topicAddr(me)])).map(lg => {
    const a = logArgs(lg, ['uint8', 'uint256', 'uint256', 'bool']);
    return { world: Number(BigInt(lg.topics[2])), slot: Number(a[0]), carId: BigInt(a[1]), parent: BigInt(a[2]), rebirth: a[3], block: blockOf(lg) };
  });
  const trials = (await getLogs(WC(), [TOPIC.trial, topicAddr(me)])).map(lg => {
    const a = logArgs(lg, ['uint8', 'uint32', 'bool']);
    return { world: Number(BigInt(lg.topics[2])), slot: Number(a[0]), mean: Number(a[1]), certified: a[2], block: blockOf(lg) };
  });
  const lastBud = {};
  for (const b of budded) lastBud[`${b.world}:${b.slot}`] = b;
  for (const wd of worlds) for (const b of wd.buds) {
    const lb = lastBud[`${wd.id}:${b.slot}`];
    b.parent = lb ? lb.parent : null;
    b.history = trials.filter(t => t.world === wd.id && t.slot === b.slot && (!lb || t.block >= lb.block)).map(t => t.mean);
    if (b.exists) CAMP.budNames.set(BigInt(b.carId).toString(), slotName(wd.id, b.slot));
  }
  let pets = [];
  try { pets = await chOwnedTokens(); } catch (e) {}
  const petNames = {};
  await Promise.all(pets.map(async id => { try { petNames[id] = (await chPetByToken(id)).name || `Pet #${id}`; } catch (e) { petNames[id] = `Pet #${id}`; } }));
  let commit = null;
  if (WL()) commit = await readGhostCommit();
  const wager = WL() ? await readWager() : null;
  const budFee = await chFee(WC(), CSEL.wcBudFee, 1_000_000n);
  CAMP.data = { worlds, chapters, budded, trials, today, pets, petNames, commit, wager, budFee };
  return CAMP.data;
}
function bestOf(w, hist) {
  if (!hist || !hist.length) return null;
  return (w.mode && w.mode.winCondition === 2) ? Math.max(...hist) : Math.min(...hist);
}
function worldBest(w) {
  let best = null;
  for (const b of w.buds) if (b.exists) { const x = bestOf(w, b.history); if (x !== null && (best === null || (passes(w, x) && !passes(w, best)) || (w.mode.winCondition === 2 ? x > best : x < best))) best = x; }
  return best;
}
/// Every certified bud this wallet holds (the growth nodes budFromBud accepts).
function certifiedBuds() {
  const out = [];
  for (const w of (CAMP.data ? CAMP.data.worlds : [])) for (const b of w.buds) if (b.exists) out.push({ world: w.id, slot: b.slot, certified: b.certified, carId: b.carId });
  return out;
}
/// Parent label for a bud: a pet (small ids are PetNFT tokens) or another bud.
function parentLabel2(parent) {
  if (parent === null || parent === undefined) return '—';
  const p = BigInt(parent);
  if (p < 1n << 64n) return `🐾 ${esc((CAMP.data.petNames || {})[Number(p)] || 'Pet #' + p)}`;
  const nm = CAMP.budNames.get(p.toString());
  return nm ? `🌱 ${nm}` : `🌱 bud ${shortId(p)}`;
}

// ============================================================ galaxy art
// Owner art direction (2026-09-28): Super Mario Galaxy. The campaign is a
// galaxy map: the Observatory (your stable) floats at the hub, each world is a
// planetoid in its own dome, launch-star arcs connect them in campaign order,
// buds orbit their world, certification is a Power Star, dailies are comets,
// the world ghost is a shadowy racer on the boss planet. SVG + a 2D-canvas
// starfield; every motion is skipped under prefers-reduced-motion.
const REDUCED = () => (typeof prefersReducedMotion === 'function' ? prefersReducedMotion() : false);
/// A twinkling, slowly drifting starfield behind `host` (position: relative).
function mountStarfield(host, density = 1) {
  const cv = document.createElement('canvas');
  cv.className = 'gxStars';
  host.prepend(cv);
  const stars = [];
  const fit = () => {
    const r = host.getBoundingClientRect();
    cv.width = Math.max(10, Math.floor(r.width)); cv.height = Math.max(10, Math.floor(r.height));
    stars.length = 0;
    const n = Math.floor(cv.width * cv.height / 2600 * density);
    for (let i = 0; i < n; i++) stars.push({ x: Math.random() * cv.width, y: Math.random() * cv.height,
      r: Math.random() < 0.08 ? 1.6 : Math.random() * 1.1 + 0.3, p: Math.random() * 6.28, s: 0.4 + Math.random() * 1.4,
      c: Math.random() < 0.15 ? '#ffe9a8' : Math.random() < 0.2 ? '#b9e6ff' : '#ffffff' });
  };
  fit();
  const ctx2 = cv.getContext('2d');
  let t0 = performance.now();
  const draw = (now) => {
    const t = (now - t0) / 1000;
    ctx2.clearRect(0, 0, cv.width, cv.height);
    for (const st of stars) {
      const a = REDUCED() ? 0.7 : 0.35 + 0.65 * Math.abs(Math.sin(st.p + t * st.s));
      const x = REDUCED() ? st.x : (st.x + t * 2.2 * st.r) % cv.width;
      ctx2.globalAlpha = a; ctx2.fillStyle = st.c;
      ctx2.beginPath(); ctx2.arc(x, st.y, st.r, 0, 6.283); ctx2.fill();
    }
    ctx2.globalAlpha = 1;
    if (!REDUCED() && cv.isConnected) requestAnimationFrame(draw);
  };
  requestAnimationFrame(draw);
  return cv;
}
const starPath = (cx, cy, R, r = R * 0.45) => {
  let d = '';
  for (let i = 0; i < 10; i++) {
    const a = -Math.PI / 2 + i * Math.PI / 5, rr = i % 2 ? r : R;
    d += (i ? 'L' : 'M') + (cx + rr * Math.cos(a)).toFixed(1) + ',' + (cy + rr * Math.sin(a)).toFixed(1);
  }
  return d + 'Z';
};
const PLANET_LOOK = {
  1: { a: '#7ee08a', b: '#1f7a3a', ring: '#f4f4f4' },   // grassy racetrack planet
  2: { a: '#9ff0ff', b: '#1c6f9c', ring: '#dff9ff' },   // wind / boost
  3: { a: '#d6b4ff', b: '#5a2f9c', ring: '#ffc94d' },   // hurdle rings
  4: { a: '#e0a36a', b: '#6b3f1d', ring: '#c98a4b' },   // crate asteroid field
  5: { a: '#c9d3e6', b: '#46526e', ring: '#ffd23a' },   // cargo-belt station
  6: { a: '#ffe08a', b: '#6b8e23', ring: '#8bc34a' },   // crop planet
};
/// One world's planet art at (cx, cy) radius r — per-world decorations.
function planetSvg(id, cx, cy, r, uid) {
  const L = PLANET_LOOK[id] || { a: '#8fa2d6', b: '#2a3768', ring: '#fff' };
  const g = `gx${uid}`;
  let deco = '';
  if (id === 1) deco = `<ellipse cx="${cx}" cy="${cy}" rx="${r * 1.45}" ry="${r * 0.38}" fill="none" stroke="${L.ring}" stroke-width="3" stroke-dasharray="6 5" opacity=".9"/>
      <path d="M${cx - r * .6},${cy + r * .15} q${r * .6},-${r * .5} ${r * 1.2},0" fill="none" stroke="#e9ffe9" stroke-width="2.2" opacity=".75"/>
      <rect x="${cx - 4}" y="${cy - r - 10}" width="8" height="11" fill="#fff"/><rect x="${cx - 4}" y="${cy - r - 10}" width="4" height="4" fill="#111"/><rect x="${cx}" y="${cy - r - 6}" width="4" height="4" fill="#111"/>`;
  else if (id === 2) deco = [0, 1, 2].map(i => `<path d="M${cx - r * 1.5},${cy - r * .3 + i * r * .35} q${r * 1.2},-${r * .6} ${r * 2.9},${r * .05}" fill="none" stroke="${L.ring}" stroke-width="${2 - i * .4}" opacity="${.8 - i * .2}" stroke-linecap="round"/>`).join('');
  else if (id === 3) deco = [0, 1, 2].map(i => `<ellipse cx="${cx}" cy="${cy}" rx="${r * (1.25 + i * .22)}" ry="${r * (0.3 + i * .06)}" fill="none" stroke="${L.ring}" stroke-width="2" opacity="${.9 - i * .25}" transform="rotate(${-18 + i * 12} ${cx} ${cy})"/>`).join('');
  else if (id === 4) deco = [[-1.5, -.6, 7], [1.45, -.2, 9], [1.2, .9, 6], [-1.2, .95, 8], [.2, -1.45, 6]].map(([dx, dy, s]) => `<rect x="${cx + dx * r - s / 2}" y="${cy + dy * r - s / 2}" width="${s}" height="${s}" rx="1.5" fill="${L.ring}" stroke="#3b2210" stroke-width="1" transform="rotate(${(dx * 40) | 0} ${cx + dx * r} ${cy + dy * r})"/>`).join('');
  else if (id === 5) deco = `<ellipse cx="${cx}" cy="${cy}" rx="${r * 1.55}" ry="${r * 0.42}" fill="none" stroke="#8a94ad" stroke-width="5" opacity=".75"/>` +
      [0, 1, 2, 3, 4, 5].map(i => { const a = i / 6 * 6.283; return `<rect x="${cx + Math.cos(a) * r * 1.55 - 4}" y="${cy + Math.sin(a) * r * .42 - 3}" width="8" height="6" fill="${L.ring}" stroke="#5a4400" stroke-width=".8"/>`; }).join('');
  else if (id === 6) deco = [0, 1, 2, 3].map(i => `<path d="M${cx - r * .8},${cy - r * .45 + i * r * .3} h${r * 1.6}" stroke="#4b6b12" stroke-width="3" opacity=".6" clip-path="url(#${g}c)"/>`).join('') +
      `<circle cx="${cx + r * .35}" cy="${cy - r * .7}" r="4" fill="#ff6b7a"/><circle cx="${cx - r * .4}" cy="${cy - r * .75}" r="3" fill="#ffc94d"/>`;
  return `<defs><radialGradient id="${g}" cx="35%" cy="30%" r="75%"><stop offset="0" stop-color="${L.a}"/><stop offset="1" stop-color="${L.b}"/></radialGradient>
      <clipPath id="${g}c"><circle cx="${cx}" cy="${cy}" r="${r}"/></clipPath></defs>
    ${id === 1 || id === 3 || id === 5 || id === 6 ? '' : deco}
    <circle cx="${cx}" cy="${cy}" r="${r}" fill="url(#${g})"/>
    <circle cx="${cx - r * .3}" cy="${cy - r * .35}" r="${r * .28}" fill="#fff" opacity=".13"/>
    ${id === 1 || id === 3 || id === 5 || id === 6 ? deco : ''}`;
}
/// SMIL orbit (skipped under reduced motion: the dot just sits on the path).
function orbitDot(cx, cy, rx, ry, dur, begin, inner, rotate) {
  const path = `M${cx - rx},${cy} a${rx},${ry} 0 1,0 ${rx * 2},0 a${rx},${ry} 0 1,0 -${rx * 2},0`;
  if (REDUCED()) {
    const a = (begin / dur) * 6.283;
    return `<g transform="translate(${(cx + rx * Math.cos(a)).toFixed(1)},${(cy + ry * Math.sin(a)).toFixed(1)})">${inner}</g>`;
  }
  return `<g>${inner}<animateMotion dur="${dur}s" begin="-${begin}s" repeatCount="indefinite" path="${path}"${rotate ? ' rotate="auto"' : ''}/></g>`;
}
function unlockedWorld(w, d) {
  if (w.rootable) return true;
  if (w.buds.some(b => b.exists)) return true;
  return d.worlds.some(x => x.buds.some(b => b.exists && b.certified));
}
const worldStar = (w) => w.buds.some(b => b.exists && b.certified);
const GX_POS = { 1: [330, 150], 2: [535, 105], 3: [735, 165], 4: [865, 335], 5: [690, 450], 6: [455, 430] };
function galaxyMapSvg(d) {
  const hub = [150, 300];
  const stars = d.worlds.filter(worldStar).length;
  const pos = (id) => GX_POS[id] || [200 + id * 110, 280];
  // launch-star arcs: hub -> W1 -> W2 -> ... (campaign order)
  const chain = [hub].concat(d.worlds.map(w => pos(w.id)));
  const lit = (i) => i === 0 ? true : worldStar(d.worlds[i - 1]);
  let arcs = '';
  for (let i = 0; i + 1 < chain.length; i++) {
    const [x1, y1] = chain[i], [x2, y2] = chain[i + 1];
    const mx = (x1 + x2) / 2, my = (y1 + y2) / 2 - 38;
    const on = lit(i);
    arcs += `<path d="M${x1},${y1} Q${mx},${my} ${x2},${y2}" fill="none" stroke="${on ? '#ffc94d' : '#3a4a86'}" stroke-width="${on ? 2.2 : 1.4}" stroke-dasharray="${on ? '2 7' : '3 9'}" stroke-linecap="round" opacity="${on ? .9 : .6}"${on && !REDUCED() ? '><animate attributeName="stroke-dashoffset" from="0" to="-18" dur="1.2s" repeatCount="indefinite"/></path>' : '/>'}
      <path d="${starPath((x1 + 2 * mx + x2) / 4, (y1 + 2 * my + y2) / 4, on ? 9 : 7)}" fill="${on ? '#ffc94d' : '#2a3768'}" stroke="${on ? '#fff3c4' : '#4a5a96'}" stroke-width="1"${on ? ' class="gxPulse"' : ''}><title>${on ? 'Launch star: lit' : 'Launch star: earn the previous world\'s Power Star to light it'}</title></path>`;
  }
  const planets = d.worlds.map(w => {
    const [cx, cy] = pos(w.id), m = WORLD_META[w.id] || { name: 'World ' + w.id };
    const open = unlockedWorld(w, d), sel = w.id === CAMP.sel, star = worldStar(w);
    const buds = w.buds.filter(b => b.exists);
    const orbit = buds.map((b, i) => orbitDot(cx, cy, 56, 20, 9 + (i % 3), i * 9 / Math.max(1, buds.length),
      `<circle r="${b.certified ? 5 : 4}" fill="${b.certified ? '#ffc94d' : '#4ef0b2'}" stroke="#0b1020" stroke-width="1.2"><title>${slotName(w.id, b.slot)}${b.certified ? ' ⭐' : ''}</title></circle>`)).join('');
    const comet = w.daily && w.daily.live ? orbitDot(cx, cy, 78, 58, 14, w.id * 2,
      `<g opacity="${w.daily.claimed ? .35 : 1}"><path d="M0,0 L-18,-5 L-18,5 Z" fill="#59d5ff" opacity=".45"/><circle r="3.5" fill="#dff7ff"/><title>📅 Daily comet: ${w.daily.claimed ? 'paid today' : '+' + w.daily.reward + ' BYTES today'}</title></g>`, true) : '';
    const best = worldBest(w);
    const tip = `${wName(w.id)} · ${MODE_NAMES[w.mode.winCondition]} · rules v${w.rules} · Trial bar ${(w.bar / 10).toFixed(1)}${best !== null ? ` · your best ${(best / 10).toFixed(1)}` : ''} · ${w.rootable ? 'entry world' : 'branch-in'}${open ? '' : ' · locked: certify a bud first'}`;
    return `<g class="gxWorld ${open ? '' : 'locked'} ${sel ? 'sel' : ''}" data-world="${w.id}" style="cursor:pointer">
      <title>${esc(tip)}</title>
      <circle cx="${cx}" cy="${cy}" r="${sel ? 84 : 76}" fill="url(#gxDome)" stroke="${sel ? '#4ef0b2' : '#2a3768'}" stroke-width="${sel ? 2 : 1}" stroke-dasharray="${sel ? '' : '2 5'}"/>
      ${planetSvg(w.id, cx, cy, 30, 'm' + w.id)}
      ${orbit}${comet}
      ${star ? `<path d="${starPath(cx + 38, cy - 44, 16)}" fill="#ffc94d" stroke="#fff6cf" stroke-width="1.5" class="gxStarGlow"><title>Power Star: a certified bud lives here</title></path>` : ''}
      ${open ? '' : `<text x="${cx}" y="${cy + 6}" text-anchor="middle" font-size="22">🔒</text>`}
      <text x="${cx}" y="${cy + 58}" text-anchor="middle" class="gxLbl">W${w.id} · ${esc(m.name)}</text>
      <text x="${cx}" y="${cy + 73}" text-anchor="middle" class="gxSub">${MODE_NAMES[w.mode.winCondition].replace('_', ' ').toLowerCase()} · ${buds.length}/9 buds</text>
    </g>`;
  }).join('');
  return `<svg class="gxSvg" viewBox="0 0 1000 540" role="img" aria-label="Campaign galaxy map">
    <defs><radialGradient id="gxDome" cx="50%" cy="45%" r="55%"><stop offset="0" stop-color="#1b2a5e" stop-opacity=".55"/><stop offset=".85" stop-color="#14224d" stop-opacity=".25"/><stop offset="1" stop-color="#59d5ff" stop-opacity=".12"/></radialGradient>
      <radialGradient id="gxHub" cx="50%" cy="35%" r="70%"><stop offset="0" stop-color="#fff3c4"/><stop offset="1" stop-color="#b48bff"/></radialGradient></defs>
    ${arcs}
    <g class="gxHub" data-hub="1" style="cursor:pointer"><title>The Observatory: your stable (${d.pets.length} pets). Pets root buds in the entry world.</title>
      <circle cx="${hub[0]}" cy="${hub[1]}" r="86" fill="url(#gxDome)" stroke="#b48bff" stroke-width="1" stroke-dasharray="2 5"/>
      <rect x="${hub[0] - 52}" y="${hub[1] + 10}" width="104" height="14" rx="7" fill="#2a3768" stroke="#b48bff"/>
      <path d="M${hub[0] - 40},${hub[1] + 10} a40,40 0 0,1 80,0 Z" fill="url(#gxHub)" opacity=".92"/>
      <rect x="${hub[0] - 4}" y="${hub[1] - 30}" width="8" height="40" fill="#0b1020" opacity=".55"/>
      <circle cx="${hub[0] - 20}" cy="${hub[1] - 6}" r="4" fill="#0b1020" opacity=".5"/><circle cx="${hub[0] + 20}" cy="${hub[1] - 6}" r="4" fill="#0b1020" opacity=".5"/>
      ${d.pets.slice(0, 6).map((pid, i) => orbitDot(hub[0], hub[1] - 4, 64, 26, 16, i * 16 / Math.min(6, d.pets.length),
        `<text font-size="13" text-anchor="middle" y="4">🐾<title>${esc(d.petNames[pid] || 'Pet #' + pid)}</title></text>`)).join('')}
      <text x="${hub[0]}" y="${hub[1] + 48}" text-anchor="middle" class="gxLbl">Observatory</text>
      <text x="${hub[0]}" y="${hub[1] + 63}" text-anchor="middle" class="gxSub">${d.pets.length} ${d.pets.length === 1 ? 'pet' : 'pets'} in your stable</text>
    </g>
    ${planets}
    <g transform="translate(22,26)"><path d="${starPath(14, 12, 14)}" fill="#ffc94d" stroke="#fff6cf" class="gxStarGlow"/>
      <text x="36" y="18" class="gxCount">${stars} / ${d.worlds.length}</text><text x="36" y="34" class="gxSub" text-anchor="start">Power Stars</text></g>
  </svg>`;
}
/// A world's own galaxy: home planet + 9 orbiting slot pets, the rung trail
/// (launch-star hops) and the boss planet (the Trial) with its ghost racer.
function worldGalaxySvg(w, chapter) {
  const rung = CAMP.rung[w.id] || 0, n = w.rungs.length;
  const home = [95, 118], boss = [905, 110];
  const xs = Array.from({ length: n }, (_, i) => 205 + i * (600 / Math.max(1, n - 1 || 1)) * (n > 1 ? 1 : 0) + (n === 1 ? 300 : 0));
  const ys = xs.map((x, i) => 118 + Math.sin(i * 1.2) * 38);
  let trail = '';
  const pts = [home].concat(xs.map((x, i) => [x, ys[i]]), [boss]);
  for (let i = 0; i + 1 < pts.length; i++) {
    const [x1, y1] = pts[i], [x2, y2] = pts[i + 1];
    trail += `<path d="M${x1},${y1} Q${(x1 + x2) / 2},${Math.min(y1, y2) - 30} ${x2},${y2}" fill="none" stroke="${i === pts.length - 2 ? '#ff6b7a' : '#ffc94d'}" stroke-width="1.6" stroke-dasharray="2 6" stroke-linecap="round" opacity=".75"/>`;
  }
  const L = PLANET_LOOK[w.id] || PLANET_LOOK[1];
  const rungs = xs.map((x, i) => `<g class="gxRung ${i === rung ? 'on' : ''}" data-rung="${i}" style="cursor:pointer"><title>Rung R${i + 1} · track #${w.rungs[i]} (click to train here)</title>
      <circle cx="${x}" cy="${ys[i]}" r="${i === rung ? 21 : 16}" fill="${i === rung ? '#b48bff' : L.b}" stroke="${i === rung ? '#fff' : L.a}" stroke-width="${i === rung ? 2.5 : 1.2}"/>
      <circle cx="${x - 5}" cy="${ys[i] - 5}" r="5" fill="#fff" opacity=".15"/>
      <text x="${x}" y="${ys[i] + 4}" text-anchor="middle" class="gxRungLbl">R${i + 1}</text></g>`).join('');
  const buds = w.buds;
  const slotPets = buds.map((b, i) => {
    const a = i / 9 * 6.283;
    const inner = `<g data-slotpick="${b.slot}" style="cursor:${b.exists ? 'pointer' : 'default'}"><circle r="${b.exists ? 8 : 5}" fill="${!b.exists ? 'none' : b.certified ? '#ffc94d' : '#4ef0b2'}" stroke="${b.exists ? '#0b1020' : '#3a4a86'}" stroke-width="${b.exists ? 1.5 : 1}" stroke-dasharray="${b.exists ? '' : '2 2'}"/>
      ${b.exists ? `<text y="3.5" text-anchor="middle" font-size="8" font-weight="800" fill="#0b1020">${b.slot + 1}</text>` : ''}<title>S${b.slot + 1}${b.exists ? (b.certified ? ' · ⭐ certified' : ` · youth · ${b.races} races`) : ' · empty'}</title></g>`;
    return orbitDot(home[0], home[1], 72, 34, 24, i * 24 / 9, inner);
  }).join('');
  const ghostLive = w.ghost && w.ghost.live;
  const ghostRacer = ghostLive ? orbitDot(boss[0], boss[1], 48, 18, 6, 0,
    `<g><ellipse rx="9" ry="6" fill="#2b2140" stroke="#c9d1e6" stroke-width="1"/><circle cx="3" cy="-1" r="1.6" fill="#ff6b7a"/><title>World ghost: a shadowy racer. Stake BYTES head-to-head.</title></g>`) : '';
  const comet = chapter ? `<g class="gxComet" data-m5="1" style="cursor:pointer"><title>M5 prankster comet: Signs &amp; mirrors flash cards</title>
      ${REDUCED() ? '' : '<animateTransform attributeName="transform" type="translate" values="0,0; 14,-6; 0,0" dur="4s" repeatCount="indefinite"/>'}
      <path d="M520,26 L470,14 L474,32 Z" fill="#b48bff" opacity=".5"/><circle cx="522" cy="24" r="9" fill="#e9d8ff" stroke="#b48bff" stroke-width="2"/>
      <text x="540" y="28" class="gxSub" text-anchor="start">M5 comet · flash cards</text></g>` : '';
  const star = worldStar(w);
  return `<svg class="gxSvg gxWorldSvg" viewBox="0 0 1000 235" role="img" aria-label="${esc(wName(w.id))} galaxy">
    ${trail}
    <g>${planetSvg(w.id, home[0], home[1], 34, 'h' + w.id)}${slotPets}
      <text x="${home[0]}" y="${home[1] + 72}" text-anchor="middle" class="gxSub">your 9 slots</text></g>
    ${rungs}
    <g class="gxBoss" data-peek="${w.trial}" style="cursor:pointer"><title>The Ghost of ${esc(WORLD_META[w.id] ? WORLD_META[w.id].name : 'the world')}: the Trial track (never a rung). Bar ${(w.bar / 10).toFixed(1)}.</title>
      <circle cx="${boss[0]}" cy="${boss[1]}" r="38" fill="#241a3d" stroke="#ff6b7a" stroke-width="2"/>
      ${[0, 1, 2, 3, 4, 5, 6, 7].map(i => { const a = i / 8 * 6.283; return `<path d="M${boss[0] + Math.cos(a) * 36},${boss[1] + Math.sin(a) * 36} L${boss[0] + Math.cos(a + .2) * 48},${boss[1] + Math.sin(a + .2) * 48} L${boss[0] + Math.cos(a + .4) * 36},${boss[1] + Math.sin(a + .4) * 36}" fill="#3d2a5c"/>`; }).join('')}
      <text x="${boss[0]}" y="${boss[1] + 9}" text-anchor="middle" font-size="26">${star ? '⭐' : '👻'}</text>${ghostRacer}
      <text x="${boss[0]}" y="${boss[1] + 66}" text-anchor="middle" class="gxLbl">Trial · bar ${(w.bar / 10).toFixed(1)}</text></g>
    ${comet}
  </svg>`;
}
/// The lineage as a CONSTELLATION: pets are anchor stars, certified buds are
/// bright stars that can branch, leaves are dim points where the line ends.
function constellationSvg(d) {
  const nodes = new Map(), kids = new Map(), roots = [];
  for (const w of d.worlds) for (const b of w.buds) if (b.exists) nodes.set(BigInt(b.carId).toString(), { w, b });
  for (const [k, n] of nodes) {
    const p = n.b.parent === null ? null : BigInt(n.b.parent).toString();
    if (p && nodes.has(p)) { if (!kids.has(p)) kids.set(p, []); kids.get(p).push(k); }
    else { const pk = 'pet:' + (p || '?'); if (!kids.has(pk)) kids.set(pk, []); kids.get(pk).push(k); }
  }
  const petKeys = [...new Set(d.pets.map(x => 'pet:' + BigInt(x).toString()).concat([...kids.keys()].filter(k => k.startsWith('pet:'))))];
  // layout: DFS rows, depth columns
  const place = new Map(); let row = 0; let maxDepth = 0;
  const walk = (key, depth) => {
    maxDepth = Math.max(maxDepth, depth);
    const ch = kids.get(key) || [];
    if (!ch.length) { place.set(key, [depth, row++]); return; }
    const start = row;
    ch.forEach(c => walk(c, depth + 1));
    place.set(key, [depth, (start + row - 1) / 2]);
  };
  petKeys.forEach(k => walk(k, 0));
  const H = Math.max(260, row * 54 + 40), W = 1000;
  const X = (dep) => 90 + dep * Math.min(230, (W - 200) / Math.max(1, maxDepth));
  const Y = (r) => 40 + r * 54;
  let lines = '', stars = '';
  for (const [k, [dep, r]] of place) for (const c of (kids.get(k) || [])) {
    const [dc, rc] = place.get(c);
    const bright = nodes.get(c).b.certified;
    lines += `<line x1="${X(dep)}" y1="${Y(r)}" x2="${X(dc)}" y2="${Y(rc)}" stroke="${bright ? '#ffc94d' : '#4a5a96'}" stroke-width="${bright ? 1.6 : 1}" opacity="${bright ? .8 : .5}" stroke-dasharray="${bright ? '' : '3 4'}"/>`;
  }
  for (const [k, [dep, r]] of place) {
    const x = X(dep), y = Y(r);
    if (k.startsWith('pet:')) {
      // a root is a pet (small PetNFT id) — or, for a parent that is no longer a
      // live bud here (a rebirthed/freed slot, a community bud), its bud name
      const id = k.slice(4), big = id !== '?' && BigInt(id) >= 1n << 64n;
      const nm = id === '?' ? 'unknown parent' : big ? (CAMP.budNames.get(id) || 'bud ' + shortId(id)) : (d.petNames[Number(id)] || 'Pet #' + id);
      stars += `<g><circle cx="${x}" cy="${y}" r="11" fill="#4ef0b2" opacity=".25"/><path d="${starPath(x, y, 9)}" fill="#4ef0b2"/><text x="${x}" y="${y + 26}" text-anchor="middle" class="gxSub" fill="#4ef0b2">${big ? '🌱' : '🐾'} ${esc(nm)}</text></g>`;
    } else {
      const { w, b } = nodes.get(k); const best = bestOf(w, b.history);
      stars += b.certified
        ? `<g><circle cx="${x}" cy="${y}" r="16" fill="#ffc94d" opacity=".18" class="gxPulse"/><path d="${starPath(x, y, 12)}" fill="#ffc94d" stroke="#fff6cf" class="gxStarGlow"/><text x="${x}" y="${y + 28}" text-anchor="middle" class="gxLbl" style="font-size:12px">${slotName(w.id, b.slot)} ⭐</text><title>${slotName(w.id, b.slot)}: certified, can branch</title></g>`
        : `<g opacity=".7"><circle cx="${x}" cy="${y}" r="4" fill="#9aa7d6"/><text x="${x}" y="${y + 20}" text-anchor="middle" class="gxSub">${slotName(w.id, b.slot)}${best !== null ? ` · ${(best / 10).toFixed(1)}` : ''}</text><title>${slotName(w.id, b.slot)}: leaf (uncertified), the line ends here</title></g>`;
    }
  }
  return `<svg class="gxSvg" viewBox="0 0 ${W} ${H}" role="img" aria-label="Lineage constellation">${lines}${stars}</svg>`;
}

// ============================================================ campaign view
async function renderCampaignView(body) {
  if (!WC()) { body.innerHTML = `<div class="card" style="padding:16px"><div class="rec">WorldCampaign isn't wired on this deployment.</div></div>`; return; }
  if (!CAMP.data || body.dataset.loaded !== '1') body.innerHTML = `<div class="card" style="padding:16px"><div class="rec" style="color:var(--ink-dim)">🗺 Reading the worlds on-chain…</div></div>`;
  const d = await loadCampaign();
  body.dataset.loaded = '1';
  if (!d.worlds.length) { body.innerHTML = `<div class="card" style="padding:16px"><div class="rec">No worlds registered yet (run RegisterWorlds.s.sol).</div></div>`; return; }
  if (!d.worlds[CAMP.sel - 1]) CAMP.sel = 1;
  const listHtml = d.worlds.map(w => {
    const m = WORLD_META[w.id] || { name: `World ${w.id}`, icon: '🌍', blurb: '' };
    const mine = w.buds.filter(b => b.exists), certs = mine.filter(b => b.certified).length;
    return `<div class="card wCard ${w.id === CAMP.sel ? 'sel' : ''}" data-world="${w.id}">
      <div class="medal">${m.icon}</div>
      <div style="min-width:0"><h3>W${w.id} · ${esc(m.name)} ${modeBadge(w.mode)}
          <span class="chipTag" title="Rules module version this world's races are pinned to (ModeSpec.rulesVersion)">rules v${w.rules}</span>
          ${w.rootable ? `<span class="chipTag ok" title="Players may root buds here straight from an owned pet.">entry world</span>` : `<span class="chipTag vio" title="Branch-in only: bud from one of YOUR certified buds (evolution flows through Trials).">branch-in</span>`}</h3>
        <div class="sub">${esc(m.blurb)}<br>${trialLine(w)} · ${w.rungs.length} rungs${w.daily && w.daily.live ? ` · 📅 daily ${w.daily.claimed ? '<b style="color:var(--mint)">✓ paid today</b>' : `+${w.daily.reward} 🪙`}` : ''}${w.ghost && w.ghost.live ? ' · 👻 ghost' : ''}</div></div>
      <div style="display:grid;gap:6px;justify-items:end">
        ${trialGauge(w, worldBest(w))}
        <span class="rec" style="font-size:11.5px;color:var(--ink-dim)">${mine.length}/9 buds${certs ? ` · <b style="color:var(--amber)">${certs} ⭐ certified</b>` : ''}</span>
      </div></div>`;
  }).join('');
  body.innerHTML = `
    <div class="sub" style="border-left:3px solid var(--mint);padding-left:10px;margin-bottom:10px;font-size:13px;color:var(--ink-dim);line-height:1.5">
      🌳 <b style="color:var(--ink)">The evolution tree.</b> Bud a pet into a world (1 USDC; the parent's brain is never touched),
      raise each bud on the world's <b>rungs</b>, then beat the world's <b>Ghost</b> (the Trial: free, forever) on a track it never trained on.
      <b style="color:var(--amber)">Certified buds</b> are growth nodes that can branch into the next world; the rest are leaves.
      Rebirth is cheap, certification is forever.</div>
    ${d.commit ? `<div class="pendingBanner" id="wgPending"><span>👻</span><div style="flex:1"><b>Trial-track ghost wager in flight</b>
      <div class="rec">${wName(d.commit.worldId)} · day ${d.commit.day} · stake <b>${d.commit.stake}</b> 🪙 burned · win pays ${d.commit.stake * WAGER_WIN_MULT} 🪙 · seed block ${d.commit.targetBlock} (settle within ${BLOCKHASH_WINDOW} blocks)</div></div>
      <button class="btn amber small" id="wgSettleBtn">Settle</button></div>` : ''}
    ${d.wager ? `<div class="pendingBanner" id="dwPending"><span>🎲</span><div style="flex:1"><b>Daily ghost wager in flight</b>
      <div class="rec">${wName(d.wager.worldId)} · day ${d.wager.day} · stake <b>${d.wager.stake}</b> 🪙 burned · win pays ${d.wager.stake * WAGER_WIN_MULT} 🪙 · seed block ${d.wager.targetBlock} (settle within ${BLOCKHASH_WINDOW} blocks)</div></div>
      <button class="btn amber small" id="dwSettleBtn">Settle</button></div>` : ''}
    <div class="card gx" id="gxMap">${galaxyMapSvg(d)}</div>
    <details class="wListFold"><summary>World list (text view)</summary><div class="wGrid" style="margin-top:8px">${listHtml}</div></details>
    <div id="worldDetail"></div>`;
  mountStarfield($('gxMap'));
  bindGalaxy(body);
  if ($('wgSettleBtn')) $('wgSettleBtn').onclick = () => settleWorldGhostFlow();
  if ($('dwSettleBtn')) $('dwSettleBtn').onclick = () => settleDailyWagerFlow();
  renderWorldDetail();
}

function selectWorld(id) {
  SND.click(); CAMP.sel = id; CAMP.slot = null;
  try { localStorage.setItem('pgp-world-sel', String(CAMP.sel)); } catch (e) {}
  const body = $('worldsBody');
  const gm = $('gxMap');
  if (gm) { const cv = gm.querySelector('canvas'); gm.innerHTML = galaxyMapSvg(CAMP.data); if (cv) gm.prepend(cv); }
  body.querySelectorAll('.wCard[data-world]').forEach(x => x.classList.toggle('sel', Number(x.dataset.world) === CAMP.sel));
  bindGalaxy(body);
  renderWorldDetail();
  $('worldDetail').scrollIntoView({ behavior: REDUCED() ? 'auto' : 'smooth', block: 'start' });
}
function bindGalaxy(body) {
  body.querySelectorAll('[data-hub]').forEach(c => c.onclick = () => { SND.click(); switchTab('parlor'); });
  body.querySelectorAll('[data-world]').forEach(c => c.onclick = () => selectWorld(Number(c.dataset.world)));
}
function renderWorldDetail() {
  const host = $('worldDetail'); if (!host || !CAMP.data) return;
  const d = CAMP.data, w = d.worlds[CAMP.sel - 1]; if (!w) return;
  const m = WORLD_META[w.id] || { name: `World ${w.id}`, icon: '🌍' };
  const chapter = d.chapters.find(c => c.world === w.id && c.live);
  if (CAMP.slot === null || !w.buds[CAMP.slot] || !w.buds[CAMP.slot].exists) {
    const first = w.buds.find(b => b.exists); CAMP.slot = first ? first.slot : null;
  }
  const selBud = CAMP.slot !== null ? w.buds[CAMP.slot] : null;
  const rung = autoRung(w, selBud);
  CAMP.rung[w.id] = rung;
  const slots = w.buds.map(b => {
    if (!b.exists) return `<div class="slot empty" data-slot="${b.slot}">
      <span style="font-size:11px;letter-spacing:1px;font-weight:800">SLOT ${b.slot + 1}</span>
      <button class="btn ghost small" data-bud="${b.slot}" title="Bud a new bloodline into this slot (${fmtUsdc(d.budFee)} USDC)">＋ Bud here</button>
      <span style="font-size:10.5px">${fmtUsdc(d.budFee)} USDC</span></div>`;
    const best = bestOf(w, b.history);
    return `<div class="slot ${b.certified ? 'cert' : ''} ${CAMP.slot === b.slot ? 'selSlot' : ''}" data-slot="${b.slot}">
      <div class="sHd"><b>S${b.slot + 1}</b>${b.certified ? `<span class="chipTag warn" title="Beat the Trial: frozen forever, a growth node that can branch into further worlds.">⭐ certified</span>` : `<span class="chipTag" title="A youth bud: trains on the rungs until it beats the Trial (or you rebirth the slot).">youth</span>`}</div>
      <div class="sStat">from ${parentLabel2(b.parent)}</div>
      <div class="sStat"><b>${b.races}</b> training races · <b>${b.trials}</b> trials${best !== null ? ` · best <b style="color:${passes(w, best) ? 'var(--mint)' : 'var(--coral)'}">${(best / 10).toFixed(1)}</b>` : ''}</div>
      ${b.history.length > 1 ? sparkline(w, b.history) : ''}
      ${w.gate ? `<div class="sStat gradRow">${w.rungs.map((_, i) => { const st = rungStatus(b, i);
        return `<span class="chipTag ${st === 'grad' ? 'ok' : st === 'lock' ? '' : 'cy'}" title="R${i + 1}: ${st === 'grad' ? 'graduated (passed its probe on fresh draws), locked against training' : st === 'lock' ? 'locked: graduate the earlier rungs first' : 'open: train here, then run its probe'}">${st === 'grad' ? '🎓' : st === 'lock' ? '🔒' : '▶'} R${i + 1}</span>`; }).join(' ')}</div>` : ''}
      ${w.retainRaces && b.lineage ? `<div class="sStat retRow" title="Cumulative skill: this bud must still drive every world its lineage certified (fresh draws, that world's probe bar) before its Trial opens.">keeps ${bitsOf(b.lineage).map(x => { const ok = bitsOf(b.retained || 0).includes(x);
        return `<span class="chipTag ${ok ? 'ok' : 'cy'}" data-retainchip="${x}">${ok ? '✓' : '⟳'} ${wName(x)}</span>`; }).join(' ')}</div>` : ''}
      ${w.gate && !b.certified && probeDue(w, b) ? `<div class="sStat probeDue" style="color:var(--violet)"><b>🔬 Probe due</b>: ${PROBE_DUE} races since this rung's last probe (the stop rule)</div>` : ''}
      ${w.gate && !b.certified && trialMissing(w, b).length ? `<div class="sStat trialLockNote" style="color:var(--amber)"><b>🔒 Trial locked</b>: ${trialMissing(w, b).join(', ')}</div>` : ''}
      ${w.gate && !b.certified && allGraduated(w, b) && !trialMissing(w, b).length ? '<div class="sStat trialPrompt" style="color:var(--amber)"><b>🎓 All rungs graduated: try the Trial!</b></div>' : ''}
      <div class="sBtns">
        ${b.certified ? `<button class="btn mint" data-branch="${b.slot}" title="Bud from this certified bud into another world (or another slot)">🌱 Branch</button>`
          : `${w.gate && allGraduated(w, b) ? '' : `<button class="btn cyan" data-train="${b.slot}" title="Train on the selected rung">🧠 Train</button>`}
             ${w.gate && !allGraduated(w, b) ? `<button class="btn violet" data-probe="${b.slot}" title="Run the rung's PROBE: eval-only races on fresh draws from the rung's track family (never trained), each ${raceBarText(w, w.gate.probeMult, 1).replace(/<\/?b>/g, '')}, plus review races on the rungs it already graduated. Passing graduates the rung. Free beyond gas; never trains.">🔬 Probe</button>` : ''}
             ${w.retainRaces && b.lineage && allGraduated(w, b) && trialMissing(w, b).length ? `<button class="btn violet" data-retain="${b.slot}" title="Run the RETENTION check: ${w.retainRaces} eval-only races on fresh draws of ${wName(bitsOf(b.lineage).find(x => !bitsOf(b.retained || 0).includes(x)))} (a world this bud's lineage certified), each within that world's probe bar. Free beyond gas; never trains.">🧭 Retain</button>` : ''}
             <button class="btn amber ${w.gate && allGraduated(w, b) && !trialMissing(w, b).length ? 'pulse' : ''} ${trialMissing(w, b).length ? 'lockedBtn' : ''}" data-trial="${b.slot}" title="${trialMissing(w, b).length ? `Trial LOCKED until every rung graduated and every lineage world is retained. Missing: ${trialMissing(w, b).join(', ')}` : 'Take the free Trial (8 eval races on never-trained tracks)'}">${trialMissing(w, b).length ? '🔒 Trial' : '👻 Trial'}</button>
             <button class="btn ghost" data-rebirth="${b.slot}" title="Rebirth: re-bud this slot from the same parent (${fmtUsdc(d.budFee)} USDC). The sphere never runs dry.">↻</button>`}
      </div></div>`;
  }).join('');
  host.innerHTML = `<div class="card wDetail">
    <h3>${m.icon} ${wName(w.id)} ${modeBadge(w.mode)} <span class="chipTag">rules v${w.rules}</span>
      ${w.mode.carryEnabled ? '<span class="chipTag cy">CARRY</span>' : ''}
      ${w.mode.tileClasses && w.mode.tileClasses.length ? `<span class="chipTag" title="Custom tile classes this world declares">tiles ${[...w.mode.tileClasses].map(x => '0x' + x.toString(16).toUpperCase()).join(' ')}</span>` : ''}</h3>
    <div class="sub" style="margin-top:4px">${trialLine(w)}${w.maxTicks ? ` · ${w.maxTicks}-tick budget` : ''}. Seeds rotate every attempt; the Trial never trains, so it is free to retry forever.
      ${w.rootable ? '' : ' <b>Branch-in world:</b> bud here from one of your ⭐ certified buds.'}</div>
    <div class="gx gxWorld" id="gxWorld" style="margin-top:12px">${worldGalaxySvg(w, chapter)}</div>
    <div class="sectionTitle" style="margin:14px 0 6px">Rungs <span style="font-weight:600;letter-spacing:0;text-transform:none">· pick the curriculum rung your buds train on</span></div>
    ${w.gate ? `<div class="rec gateNote" style="font-size:12px;color:var(--ink-dim);margin-bottom:6px">🎓 <b style="color:var(--ink)">Probe-gated curriculum.</b> Train a rung, then run its <b>🔬 probe</b>: ${w.gate.probeRaces} eval-only races on fresh draws from the rung's family (tracks it never trained on), each ${raceBarText(w, w.gate.probeMult, 1)}, plus ${w.gate.reviewRaces} review races on the rungs it already graduated. Passing <b>graduates</b> the rung: it locks (no overtraining) and the next rung opens. Training a later rung <b>rehearses</b> graduated rungs 1 race in ${w.gate.rehearse} so earlier skill is not forgotten. A rung trains at most <b>${PROBE_DUE} races between probes</b> (no overtraining by never probing), and the <b>Trial is locked</b> until every rung graduated.${w.retainRaces ? ` <b>Cumulative skill:</b> a bud keeps the worlds its lineage certified${w.priorEvery ? `: 1 training race in ${w.priorEvery} replays their lessons` : ''}, and must pass a 🧭 <b>retention check</b> (${w.retainRaces} fresh draws of each) before its Trial opens.` : ''}${w.promoteTo ? ` Buds here are <b>promoted</b> to a kind-${w.promoteTo} brain and train only the new verb head: their driving is kept exactly.` : ''}</div>` : ''}
    <div class="rungRow">${w.rungs.map((t, i) => { const st = w.gate ? rungStatus(selBud, i) : 'open';
      return `<button class="rung ${i === rung ? 'on' : ''} ${st}" data-rung="${i}" title="Track #${t}${st === 'grad' ? ' · graduated (locked)' : st === 'lock' ? ' · locked until the earlier rungs graduate' : ''}">${st === 'grad' ? '🎓 ' : st === 'lock' ? '🔒 ' : ''}R${i + 1}</button>`; }).join('')}
      <button class="rung" data-peek="${w.rungs[rung]}" title="Preview the selected rung">👁 preview</button>
      <button class="rung" data-peek="${w.trial}" title="The Trial track: never a rung (certification is transfer)">👻 trial track</button>
      <span class="rec" style="font-size:11.5px;color:var(--ink-dim);margin-left:auto">train ×<select id="trainN" class="fld" style="width:auto;display:inline-block;padding:3px 6px">${[1, 4, 8, 16].map(n => `<option ${n === (CAMP.trainN || 8) ? 'selected' : ''}>${n}</option>`).join('')}</select> per tx</span></div>
    <div class="sectionTitle" style="margin:16px 0 8px">Your 9 slots <span style="font-weight:600;letter-spacing:0;text-transform:none">· budding is unlimited, certification is the scarce act</span></div>
    <div class="slotGrid">${slots}</div>
    <div id="slotPanel"></div>
  </div>`;
  mountStarfield($('gxWorld'), 0.8);
  host.querySelectorAll('[data-rung]').forEach(b => b.onclick = () => {
    SND.click();
    const i = Number(b.dataset.rung), st = w.gate ? rungStatus(selBud, i) : 'open';
    if (st !== 'open') { toast(st === 'grad' ? `R${i + 1} is graduated: locked against training (its skill is kept by rehearsal).` : `R${i + 1} is locked: graduate the earlier rungs first.`, 2600); return; }
    CAMP.rung[w.id] = i; renderWorldDetail();
  });
  host.querySelectorAll('[data-probe]').forEach(b => b.onclick = () => probeBud(w.id, Number(b.dataset.probe), b));
  host.querySelectorAll('[data-slotpick]').forEach(g => g.onclick = () => {
    const sl = Number(g.dataset.slotpick);
    if (w.buds[sl].exists) { CAMP.slot = sl; renderWorldDetail(); } else openBudModal(w.id, sl);
  });
  host.querySelectorAll('[data-m5]').forEach(g => g.onclick = () => { const c = $('m5Card'); if (c) c.scrollIntoView({ behavior: 'smooth', block: 'center' }); else toast(CAMP.slot === null ? 'Bud into a slot first: the M5 comet teaches a youth bud.' : 'The M5 comet is for youth buds (certified buds are frozen).'); });
  host.querySelectorAll('[data-peek]').forEach(b => b.onclick = () => peekTrack(Number(b.dataset.peek)));
  $('trainN').onchange = () => { CAMP.trainN = Number($('trainN').value); };
  host.querySelectorAll('.slot[data-slot]').forEach(el2 => el2.onclick = (e) => {
    if (e.target.closest('button')) return;
    const s = Number(el2.dataset.slot); if (!w.buds[s].exists) return;
    CAMP.slot = s; renderWorldDetail();
  });
  host.querySelectorAll('[data-bud]').forEach(b => b.onclick = () => openBudModal(w.id, Number(b.dataset.bud)));
  host.querySelectorAll('[data-rebirth]').forEach(b => b.onclick = () => quickRebirth(w.id, Number(b.dataset.rebirth), b));
  host.querySelectorAll('[data-branch]').forEach(b => b.onclick = () => openBudModal(null, null, { world: w.id, slot: Number(b.dataset.branch) }));
  host.querySelectorAll('[data-train]').forEach(b => b.onclick = () => trainBud(w.id, Number(b.dataset.train), b));
  host.querySelectorAll('[data-trial]').forEach(b => b.onclick = () => {
    const miss = trialMissing(w, w.buds[Number(b.dataset.trial)]);
    if (miss.length) { SND.click(); toast(`🔒 Trial locked: ${miss.join(', ')}.`, 3200); return; }
    trialBud(w.id, Number(b.dataset.trial), b);
  });
  host.querySelectorAll('[data-retain]').forEach(b => b.onclick = () => retainBud(w.id, Number(b.dataset.retain), b));
  renderSlotPanel(w, chapter);
}
function sparkline(w, hist) {
  const W = 120, H = 22, ev = w.mode.winCondition === 2;
  const vals = hist.slice(-12), mx = Math.max(w.bar, ...vals) * 1.1, mn = 0;
  const y = (v) => H - 2 - (v - mn) / (mx - mn || 1) * (H - 4);
  const pts = vals.map((v, i) => `${(i / Math.max(1, vals.length - 1)) * (W - 4) + 2},${y(v).toFixed(1)}`).join(' ');
  return `<svg width="${W}" height="${H}" title="Trial score history (${ev ? 'higher' : 'lower'} is better)" style="display:block">
    <line x1="0" x2="${W}" y1="${y(w.bar)}" y2="${y(w.bar)}" stroke="#ffc94d" stroke-dasharray="3 3" stroke-width="1"/>
    <polyline points="${pts}" fill="none" stroke="#59d5ff" stroke-width="1.6"/></svg>`;
}

function renderSlotPanel(w, chapter) {
  const host = $('slotPanel'); if (!host) return;
  const d = CAMP.data;
  if (CAMP.slot === null) {
    host.innerHTML = `<div class="rec" style="margin-top:14px;color:var(--ink-dim);font-size:13px">${w.rootable
      ? 'Bud one of your pets into an empty slot to start this world.' : 'This world is branch-in only: certify a bud in an earlier world, then press 🌱 Branch on it.'}</div>`;
    return;
  }
  const b = w.buds[CAMP.slot];
  const key = `${w.id}:${b.slot}`;
  const last = CAMP.last[key];
  const parts = [];
  parts.push(`<div class="sectionTitle" style="margin:16px 0 6px">${slotName(w.id, b.slot)} ${b.certified ? '⭐' : ''} <span style="font-weight:600;letter-spacing:0;text-transform:none">· car ${shortId(b.carId)}</span></div>`);
  if (last) parts.push(`<div class="rewardLine"><span>${last.text}</span>${last.replay ? `<button class="btn ghost small" id="watchLast">▶ Watch</button>` : ''}</div>`);
  if (!b.certified && b.races === 0 && b.parent !== null && BigInt(b.parent) < 1n << 64n) {
    parts.push(`<div class="sub" style="border-left:3px solid var(--amber);padding-left:10px;margin:6px 0 10px;font-size:12.5px">
      <b>Tip:</b> a bud of <b>certified stock</b> (a Genesis starter line) may already beat this Ghost. The Trial is free: take it <b>before</b> training,
      since youth training at high exploration can erode an inherited skill (finding #19).</div>`);
  }
  parts.push(`<div class="kv">
    <div class="stat"><span class="k">Training races</span><span class="v">${b.races}</span></div>
    <div class="stat"><span class="k">Trial attempts</span><span class="v">${b.trials}</span></div>
    <div class="stat"><span class="k">Best trial</span><span class="v">${bestOf(w, b.history) !== null ? (bestOf(w, b.history) / 10).toFixed(1) : '—'}</span></div>
    <div class="stat"><span class="k">Status</span><span class="v" style="font-size:14px;color:${b.certified ? 'var(--amber)' : 'var(--ink-dim)'}">${b.certified ? '⭐ growth node' : 'youth (leaf)'}</span></div>
  </div>`);
  // M5 flash-card chapter
  if (chapter && !b.certified) {
    parts.push(`<div class="card" style="padding:12px 14px;margin-top:12px;background:var(--card2)" id="m5Card">
      <b>📖 M5 · Signs &amp; mirrors</b> <span class="rec" style="color:var(--ink-dim);font-size:12px">some worlds speak: teach your bud to listen</span>
      <div class="rec" id="m5State" style="font-size:12.5px;color:var(--ink-dim);margin-top:4px">Reading chapter progress…</div></div>`);
  }
  // world daily + ghost
  if (w.daily && w.daily.live) {
    parts.push(`<div id="wlDailyCard"></div>
      <div class="rewardLine" style="margin-top:6px"><span>📅 <b>Solo daily</b>${w.mode.winCondition === 2 ? ' (≥1 event pays)' : ' (finish pays)'} · +${w.daily.reward} 🪙 once a day · <span title="Finishing any world daily on a Monday (UTC) enters this bud in the Treasury's weekly Monday pot.">💵 Monday-pot entry</span></span>
      <span>${w.daily.claimed ? '<span class="chipTag ok">✓ paid today</span> ' : ''}<button class="btn cyan small" id="runDaily">Run solo daily</button></span></div>
      <div id="wlWagerPanel"></div>`);
  }
  if (w.ghost && w.ghost.live) {
    const gm = w.ghost.maxStake;
    const why = d.commit ? 'disabled title="Settle your pending trial-track wager first"' : w.ghost.wagered ? 'disabled title="One try per world per day: come back tomorrow"' : !gm ? 'disabled title="This world\'s daily pays no reward, so its wagers are closed"' : '';
    parts.push(`<div class="rewardLine"><span>👻 <b>Trial-track ghost wager</b> · head-to-head vs the world ghost on the trial track · double or nothing: a win pays <b style="color:var(--amber)">2× stake</b> (max stake ${gm} 🪙 = the daily reward), a loss burns it · one try per world per day${w.ghost.wagered ? ' · <span class="chipTag">✓ today\'s try used</span>' : ''}</span>
      <span><input type="number" id="ghostStake" min="${WAGER_MIN}" max="${gm}" value="${Math.max(WAGER_MIN, Math.min(10, gm))}" class="fld" style="width:70px;display:inline-block"> 🪙 <button class="btn amber small" id="ghostGo" ${why}>Challenge</button></span></div>`);
  }
  parts.push(`<div class="modalBtns" style="justify-content:flex-start;flex-wrap:wrap;gap:6px;margin-top:12px">
    ${b.certified ? '' : `<button class="btn ghost small" id="slotRebirth">↻ Rebirth (${fmtUsdc(d.budFee)} USDC)</button>`}
    <button class="btn ghost small" id="slotRebud">🌱 Re-bud from another parent…</button>
    <button class="btn ghost small" id="slotDelete" style="color:var(--coral)">🗑 Free slot</button>
  </div>`);
  host.innerHTML = parts.join('');
  if ($('watchLast')) $('watchLast').onclick = () => replayLast(w, b, last);
  if ($('runDaily')) $('runDaily').onclick = () => runWorldDaily(w, b.slot);
  if ($('wlDailyCard')) renderWorldDailyCard(w);
  if ($('wlWagerPanel')) renderWagerPanel(w, b);
  if ($('ghostGo')) $('ghostGo').onclick = () => challengeWorldGhostFlow(w, b.slot, Number($('ghostStake').value), w.ghost.maxStake);
  if ($('slotRebirth')) $('slotRebirth').onclick = () => quickRebirth(w.id, b.slot, $('slotRebirth'));
  $('slotRebud').onclick = () => openBudModal(w.id, b.slot);
  $('slotDelete').onclick = () => deleteBudFlow(w.id, b.slot, b.certified);
  if (chapter && !b.certified) renderM5(w, b, chapter);
}

// ---- rung / trial track preview (a still of the track, no race) ----
async function peekTrack(id) {
  const t = await chGetTrack(id);
  const ts = Math.max(8, Math.min(Math.floor(440 / t.w), Math.floor(320 / t.h), 28));
  showModal(`<h2>👁 Track #${id}</h2><div class="sub">${t.w}×${t.h}${t.fastest ? ` · par ${t.fastest} ticks` : ''}</div>
    <canvas id="peekCv" width="${t.w * ts}" height="${t.h * ts}" style="display:block;margin:12px auto 0;border-radius:8px;max-width:100%"></canvas>
    <div class="modalBtns"><button class="btn ghost" id="mCancel">Close</button></div>`);
  $('mCancel').onclick = closeModal;
  const cx = $('peekCv').getContext('2d');
  for (let y = 0; y < t.h; y++) for (let x = 0; x < t.w; x++) {
    const c = t.grid[y][x];
    cx.fillStyle = c.wall ? '#0b1020' : c.finish ? '#4ef0b2' : c.start ? '#59d5ff' : c.hurdle ? '#b48bff' : c.crate ? '#c98a4b'
      : c.plot ? '#6b8e23' : c.item ? '#ffd23a' : c.deposit ? '#2fbf8f' : c.sticky ? '#7a5c2e' : c.speed > 1 ? '#ffc94d' : '#2a3768';
    cx.fillRect(x * ts, y * ts, ts - 1, ts - 1);
  }
}

// ---- bud / rebirth / delete ----
function kindChip(k) { return `<span class="chipTag" style="font-size:10px">${KIND_NAMES[k] || 'kind ' + k}</span>`; }
async function brainKindOf(id) { try { return (await RPC.call(ENGINE_A(), CSEL.brainKind, ['uint256'], [BigInt(id)], ['uint8']))[0]; } catch (e) { return 0; } }
/// Bud modal. Destination (worldId, slot) and/or a preset source {world, slot}
/// (the 🌱 Branch button on a certified bud).
async function openBudModal(worldId, slot, preSrc) {
  const d = CAMP.data;
  showModal(`<h2>🌱 Bud a new bloodline</h2><div class="sub">Reading your stable…</div>`);
  const srcBuds = certifiedBuds();
  const petKinds = {}; for (const id of d.pets) petKinds[id] = await brainKindOf(id);
  const budKinds = {}; for (const b of srcBuds) budKinds[`${b.world}:${b.slot}`] = await brainKindOf(b.carId);
  let dstW = worldId || (preSrc ? (d.worlds.find(w => w.id !== preSrc.world && !w.rootable) || d.worlds[0]).id : CAMP.sel);
  let dstS = slot !== null && slot !== undefined ? slot : null;
  let src = preSrc ? { kind: 'bud', world: preSrc.world, slot: preSrc.slot } : null;
  const draw = () => {
    const w = d.worlds[dstW - 1];
    if (dstS === null) { const e = w.buds.find(b => !b.exists); dstS = e ? e.slot : 0; }
    const occupant = w.buds[dstS];
    if (!src || (src.kind === 'pet' && !w.rootable)) {
      const ok1 = srcBuds.find(b => b.certified && (!w.sources || bitsOf(w.sources).includes(b.world)));
      src = w.rootable && d.pets.length ? { kind: 'pet', id: d.pets[d.pets.length - 1] } : (ok1 ? { kind: 'bud', world: ok1.world, slot: ok1.slot } : null);
    }
    const petRows = d.pets.map(id => `<label class="rewardLine" style="cursor:${w.rootable ? 'pointer' : 'not-allowed'};opacity:${w.rootable ? 1 : .5}">
      <span><input type="radio" name="budSrc" value="pet:${id}" ${src && src.kind === 'pet' && src.id === id ? 'checked' : ''} ${w.rootable ? '' : 'disabled'}> 🐾 ${esc(d.petNames[id] || 'Pet #' + id)} <span class="rec" style="color:var(--ink-dim)">#${id}</span></span>${kindChip(petKinds[id])}</label>`).join('');
    // allowed source worlds (WorldCampaign.setSources; 0 == any): skill stacking
    // opens a branch only once its lineage measurably carries the earlier worlds
    const okSrc = (b) => b.certified && (!w.sources || bitsOf(w.sources).includes(b.world));
    if (src && src.kind === 'bud' && !okSrc({ certified: true, world: src.world })) src = null;
    const budRows = srcBuds.map(b => `<label class="rewardLine" style="cursor:${okSrc(b) ? 'pointer' : 'not-allowed'};opacity:${okSrc(b) ? 1 : .55}" title="${!b.certified ? 'Leaf: not certified, cannot bear buds (evolution flows through Trials).' : okSrc(b) ? 'Certified: a growth node, can bear buds.' : `${wName(dstW)} accepts buds of ${bitsOf(w.sources).map(wName).join(', ')} only: a ${wName(b.world)} lineage does not yet keep the driving this world builds on.`}">
      <span><input type="radio" name="budSrc" value="bud:${b.world}:${b.slot}" ${src && src.kind === 'bud' && src.world === b.world && src.slot === b.slot ? 'checked' : ''} ${okSrc(b) ? '' : 'disabled'}> ${b.certified ? '⭐' : '🍃'} ${slotName(b.world, b.slot)}</span>
      <span>${!b.certified ? '<span class="chipTag">leaf</span>' : okSrc(b) ? '<span class="chipTag warn">certified · can branch</span>' : `<span class="chipTag">not a source for ${wName(dstW)}</span>`} ${kindChip(budKinds[`${b.world}:${b.slot}`])}</span></label>`).join('');
    showModal(`
      <h2>🌱 Bud into ${wName(dstW)}</h2>
      <div class="sub">An asexual <b>self-cross</b> of the parent with a 15% mutation and full inheritance. The parent's brain is <b>never touched</b>.</div>
      <div class="formGrid">
        <label>World<select id="budW">${d.worlds.map(x => `<option value="${x.id}" ${x.id === dstW ? 'selected' : ''}>${wName(x.id)}${x.rootable ? '' : ' (branch-in)'}</option>`).join('')}</select></label>
        <label>Slot<select id="budS">${w.buds.map(x => `<option value="${x.slot}" ${x.slot === dstS ? 'selected' : ''}>S${x.slot + 1}${x.exists ? (x.certified ? ' · ⭐ occupied' : ' · occupied (rebirth)') : ' · empty'}</option>`).join('')}</select></label>
      </div>
      ${occupant.exists ? `<div class="sub" style="border-left:3px solid ${occupant.certified ? 'var(--coral)' : 'var(--amber)'};padding-left:10px;margin-top:10px">
        ${occupant.certified ? `<b style="color:var(--coral)">This overwrites a CERTIFIED bud.</b> Its growth-node status is lost for good.` : `<b>Rebirth.</b> The slot's current bud (${occupant.races} races, ${occupant.trials} trials) is replaced.`}</div>` : ''}
      <div class="sectionTitle" style="margin:14px 0 4px">Parent</div>
      ${w.rootable ? `<div class="rec" style="font-size:11.5px;color:var(--ink-dim)">Your pets (entry world: any pet can root a bud)</div>${petRows || '<div class="rec">No pets yet.</div>'}` : `<div class="rec" style="font-size:12px;color:var(--ink-dim)">${wName(dstW)} is <b>branch-in only</b>: pick one of your certified buds.</div>`}
      <div class="rec" style="font-size:11.5px;color:var(--ink-dim);margin-top:8px">Your buds (only ⭐ certified buds can bear children)</div>
      ${budRows || '<div class="rec" style="font-size:12px">No buds yet.</div>'}
      <div id="budCost" style="margin-top:12px"></div>
      <div class="modalBtns"><button class="btn ghost" id="mCancel">Cancel</button>
        <button class="btn mint" id="mBud" style="flex:2" ${src ? '' : 'disabled'}>${occupant.exists ? '↻ Rebirth' : '🌱 Bud'} into S${dstS + 1}</button></div>`);
    $('budW').onchange = () => { dstW = Number($('budW').value); dstS = null; draw(); };
    $('budS').onchange = () => { dstS = Number($('budS').value); draw(); };
    document.querySelectorAll('input[name=budSrc]').forEach(r => r.onchange = () => {
      const [k, a, b2] = r.value.split(':');
      src = k === 'pet' ? { kind: 'pet', id: Number(a) } : { kind: 'bud', world: Number(a), slot: Number(b2) };
    });
    $('mCancel').onclick = closeModal;
    fillUsdcCost('budCost', WC(), d.budFee, occupant.exists ? 'Rebirth fee' : 'Bud fee');
    $('mBud').onclick = async () => {
      $('mBud').disabled = true;
      try { await doBud(dstW, dstS, src); closeModal(); }
      catch (e) { $('mBud').disabled = false; }
    };
  };
  draw();
}
async function doBud(worldId, slot, src) {
  const seed = rnd32();
  const d = CAMP.data;
  await payUsdc(WC(), d.budFee, 'budding', () => src.kind === 'pet'
    ? sendTx('budFromPet', CSEL.wcBudFromPet, ['uint32', 'uint8', 'uint256', 'uint32'], [worldId, slot, src.id, seed], WC())
    : sendTx('budFromBud', CSEL.wcBudFromBud, ['uint32', 'uint8', 'uint32', 'uint8', 'uint32'], [worldId, slot, src.world, src.slot, seed], WC()));
  SND.chime(); playBirthAnim();
  toast(`🌱 ${slotName(worldId, slot)} budded from ${src.kind === 'pet' ? esc(d.petNames[src.id] || 'your pet') : slotName(src.world, src.slot)}. Raise it on the rungs.`, 3000);
  CAMP.sel = worldId; CAMP.slot = slot;
  CAMP.last[`${worldId}:${slot}`] = { text: '🌱 Freshly budded: 0 races, no trials yet.' };
  await renderCampaignView($('worldsBody'));
}
/// Cheap, fast rebirth: same parent as the slot's last budding, one click.
async function quickRebirth(worldId, slot, btn) {
  const d = CAMP.data, b = d.worlds[worldId - 1].buds[slot];
  if (b.parent === null) return openBudModal(worldId, slot);
  const p = BigInt(b.parent);
  let src;
  if (p < 1n << 64n) src = { kind: 'pet', id: Number(p) };
  else {
    const sb = certifiedBuds().find(x => BigInt(x.carId) === p);
    if (!sb || !sb.certified) return openBudModal(worldId, slot);
    src = { kind: 'bud', world: sb.world, slot: sb.slot };
  }
  if (btn) btn.disabled = true;
  try { await doBud(worldId, slot, src); } catch (e) { if (btn) btn.disabled = false; }
}
async function deleteBudFlow(worldId, slot, certified) {
  showModal(`<h2>🗑 Free ${slotName(worldId, slot)}?</h2>
    <div class="sub">${certified ? '<b style="color:var(--coral)">This bud is certified.</b> Freeing the slot abandons a growth node for good.' : 'The bud is abandoned; a later bud into this slot starts fresh.'} Free, no refund of the bud fee.</div>
    <div class="modalBtns"><button class="btn ghost" id="mCancel">Keep it</button><button class="btn amber" id="mDel">Free the slot</button></div>`);
  $('mCancel').onclick = closeModal;
  $('mDel').onclick = async () => {
    try { await sendTx('deleteBud', CSEL.wcDeleteBud, ['uint32', 'uint8'], [worldId, slot], WC()); closeModal(); CAMP.slot = null; await renderCampaignView($('worldsBody')); }
    catch (e) {}
  };
}

// ---- train / trial ----
async function trainBud(worldId, slot, btn) {
  const w = CAMP.data.worlds[worldId - 1];
  const rung = autoRung(w, w.buds[slot]), n = CAMP.trainN || 8;
  if (w.gate && rungStatus(w.buds[slot], rung) !== 'open') { toast('Every rung is graduated: take the Trial.', 2600); return; }
  const sb = w.buds[slot];
  if (w.gate && ((sb.sinceProbe || 0) + n > PROBE_DUE)) {
    toast(`🔬 Probe due: a rung trains at most ${PROBE_DUE} races between probes (${sb.sinceProbe || 0} so far). Run the probe${sb.sinceProbe ? '' : ' or train fewer races'}.`, 3400); return;
  }
  if (btn) { btn.disabled = true; btn.textContent = '⏳'; }
  try {
    await sendTx('train', CSEL.wcTrain, ['uint32', 'uint8', 'uint256', 'uint32'], [worldId, slot, rung, n], WC());
    SND.chime();
    const b = w.buds[slot];
    CAMP.last[`${worldId}:${slot}`] = { what: 'train', text: `🧠 Trained <b>${n}</b> races on R${rung + 1} (lifetime ${b.races + n})${w.gate && b.graduated ? `, 1 in ${w.gate.rehearse} a rehearsal of a graduated rung` : ''}. ${w.gate ? 'Run the 🔬 probe to graduate it.' : ''}`, replay: true, track: w.rungs[rung], training: true };
    CAMP.slot = slot;
    await renderCampaignView($('worldsBody'));
  } catch (e) { if (btn) { btn.disabled = false; btn.textContent = '🧠 Train'; } }
}
/// Run a rung's PROBE (eval only): the Probe event carries every race's steps
/// and bar, so the result renders the same on chain and in the demo.
async function probeBud(worldId, slot, btn) {
  const w = CAMP.data.worlds[worldId - 1], b = w.buds[slot];
  const rung = autoRung(w, b);
  if (btn) { btn.disabled = true; btn.textContent = '⏳'; }
  let rec;
  try { rec = await sendTx('probe', CSEL.wcProbe, ['uint32', 'uint8', 'uint256'], [worldId, slot, rung], WC()); }
  catch (e) { if (btn) { btn.disabled = false; btn.textContent = '🔬 Probe'; } return; }
  const lg = receiptLogs(rec, TOPIC.probe)[0];
  const a = lg ? logArgs(lg, ['uint8', 'uint256', 'bool', 'bool', 'uint16[]', 'uint16[]']) : [slot, rung, false, false, [], []];
  const passed = !!a[2], grad = !!a[3], steps = (a[4] || []).map(Number), bars = (a[5] || []).map(Number);
  CAMP.last[`${worldId}:${slot}`] = { what: 'probe', text: `🔬 Probe R${rung + 1}: ${passed ? (grad ? '<b style="color:var(--mint)">🎓 GRADUATED</b>' : '<b style="color:var(--mint)">passed</b>') : '<b style="color:var(--coral)">not yet</b>'} (${steps.length} races)`, replay: true, track: w.rungs[rung] };
  CAMP.slot = slot;
  if (grad) SND.fanfare(); else if (passed) SND.chime(); else SND.sad();
  const nCur = w.gate ? w.gate.probeRaces : steps.length;
  const evP = w.mode.winCondition === 2;   // EVENT_COUNT probe: score = events, bar = the per-race minimum
  const rows = steps.map((st, i) => `<tr><td>${i < nCur ? `R${rung + 1} draw` : 'review'}</td><td>${evP ? st : st ? st : 'DNF'}</td><td>${evP ? '≥' : '≤'} ${bars[i]}</td><td>${(evP ? st >= bars[i] : st && st <= bars[i]) ? '✅' : '❌'}</td></tr>`).join('');
  const allDone = grad && w.rungs.every((_, i) => i === rung || ((b.graduated >> i) & 1));
  showModal(`<h2>🔬 Probe · ${slotName(worldId, slot)} · R${rung + 1}</h2>
    <div class="sub">Eval-only races on fresh draws from R${rung + 1}'s track family (never trained), then review races on the rungs it already graduated. Every race must ${w.gate && w.mode.winCondition === 2 ? `score its bar (≥ ${w.gate.probeMult} ${EVENT_NOUN[w.mode.winEventClass] || 'events'})` : `finish within its bar (${w.gate ? (w.gate.probeMult / 10000).toFixed(1) : '1.5'}× that draw's best time)`}. ${steps.length < (w.gate ? w.gate.probeRaces + (b.graduated ? w.gate.reviewRaces : 0) : 0) ? 'The probe stops at the first race over its bar.' : ''}</div>
    <table class="probeTbl" style="width:100%;margin-top:8px;font-size:12.5px"><tr><th>race</th><th>steps</th><th>bar</th><th></th></tr>${rows}</table>
    <div class="rewardLine" style="margin-top:8px"><span>Result</span><b style="color:${passed ? 'var(--mint)' : 'var(--coral)'}">${grad ? `🎓 R${rung + 1} graduated: locked, ${rung + 1 < w.rungs.length ? `R${rung + 2} opens` : 'the curriculum is complete'}` : passed ? 'passed (this rung is locked or already graduated: no change)' : 'not yet: keep training this rung (or rebirth a stuck bud)'}</b></div>
    ${allDone ? '<div class="sub" style="margin-top:8px;color:var(--amber)"><b>🎓 Every rung graduated. Try the Trial!</b></div>' : ''}
    <div class="modalBtns"><button class="btn mint" id="mCancel">${allDone ? 'To the Trial' : 'Back to training'}</button></div>`);
  $('mCancel').onclick = closeModal;
  renderCampaignView($('worldsBody'));
}
/// RETENTION (owner ruling 2026-10-02 #3): eval-only races on fresh draws of
/// the first lineage world the bud has not retained yet. Recorded only once
/// every rung graduated; the Trial needs every lineage world recorded.
async function retainBud(worldId, slot, btn) {
  const w = CAMP.data.worlds[worldId - 1], b = w.buds[slot];
  const prior = bitsOf(b.lineage || 0).find(x => !bitsOf(b.retained || 0).includes(x));
  if (prior === undefined) return;
  if (btn) { btn.disabled = true; btn.textContent = '⏳'; }
  let rec;
  try { rec = await sendTx('retain', CSEL.wcRetain, ['uint32', 'uint8', 'uint32'], [worldId, slot, prior], WC()); }
  catch (e) { if (btn) { btn.disabled = false; btn.textContent = '🧭 Retain'; } return; }
  const lg = receiptLogs(rec, TOPIC.retain)[0];
  const a = lg ? logArgs(lg, ['uint8', 'uint32', 'bool', 'bool', 'uint16[]', 'uint16[]']) : [slot, prior, false, false, [], []];
  const passed = !!a[2], recd = !!a[3], steps = (a[4] || []).map(Number), bars = (a[5] || []).map(Number);
  const pw = CAMP.data.worlds[prior - 1];
  CAMP.last[`${worldId}:${slot}`] = { what: 'retain', text: `🧭 Retention ${wName(prior)}: ${recd ? '<b style="color:var(--mint)">✓ retained</b>' : passed ? '<b style="color:var(--mint)">passed</b> (graduate every rung to record it)' : '<b style="color:var(--coral)">lost</b>'} (${steps.length} races)`, replay: true, track: pw ? pw.rungs[0] : w.rungs[0] };
  CAMP.slot = slot;
  if (recd) SND.fanfare(); else if (passed) SND.chime(); else SND.sad();
  const rows = steps.map((st, i) => `<tr><td>${wName(prior)} draw ${i + 1}</td><td>${st ? st : 'DNF'}</td><td>≤ ${bars[i]}</td><td>${st && st <= bars[i] ? '✅' : '❌'}</td></tr>`).join('');
  showModal(`<h2>🧭 Retention · ${slotName(worldId, slot)} · ${wName(prior)}</h2>
    <div class="sub">This bud's lineage certified ${wName(prior)}: it must still drive it. Eval-only races on <b>fresh draws</b> of ${wName(prior)}'s probe pools, each within that world's probe bar; the check stops at the first race over its bar.</div>
    <table class="probeTbl" style="width:100%;margin-top:8px;font-size:12.5px"><tr><th>race</th><th>steps</th><th>bar</th><th></th></tr>${rows}</table>
    <div class="rewardLine" style="margin-top:8px"><span>Result</span><b style="color:${passed ? 'var(--mint)' : 'var(--coral)'}">${recd ? `✓ ${wName(prior)} retained` : passed ? 'passed, not recorded: graduate every rung first' : `${wName(prior)} is lost: this bud cannot take the Trial (rebirth it; training rehearses ${wName(prior)} 1 race in ${w.priorEvery || '—'})`}</b></div>
    <div class="modalBtns"><button class="btn mint" id="mCancel">OK</button></div>`);
  $('mCancel').onclick = closeModal;
  renderCampaignView($('worldsBody'));
}
async function trialBud(worldId, slot, btn) {
  const w = CAMP.data.worlds[worldId - 1];
  if (btn) { btn.disabled = true; btn.textContent = '⏳'; }
  let rec;
  try { rec = await sendTx('trial', CSEL.wcTrial, ['uint32', 'uint8'], [worldId, slot], WC()); }
  catch (e) { if (btn) { btn.disabled = false; btn.textContent = '👻 Trial'; } return; }
  const lg = receiptLogs(rec, TOPIC.trial)[0];
  const a = lg ? logArgs(lg, ['uint8', 'uint32', 'bool']) : [slot, 0, false];
  const mean = Number(a[1]), cert = !!a[2];
  CAMP.last[`${worldId}:${slot}`] = { what: 'trial', text: `👻 Trial: ${w.pool ? `mean <b>${(mean / 10).toFixed(1)}</b> ${w.mode.winCondition === 2 ? EVENT_NOUN[w.mode.winEventClass] || 'events' : 'steps'} (≥ ${w.pool.need} of 8 ${raceBarText(w, w.pool.mult)})` : `mean <b>${(mean / 10).toFixed(1)}</b> vs bar ${(w.bar / 10).toFixed(1)}`} → ${cert ? '<b style="color:var(--amber)">⭐ CERTIFIED</b>' : '<b style="color:var(--coral)">not yet</b>'}`, replay: true, track: w.trial, trial: true };
  CAMP.slot = slot;
  if (cert) SND.fanfare(); else SND.sad();
  showTrialResult(w, slot, mean, cert);
  renderCampaignView($('worldsBody'));
}
function showTrialResult(w, slot, mean, cert) {
  const ev = w.mode.winCondition === 2;
  const nStars = CAMP.data ? CAMP.data.worlds.filter(x => x.id === w.id || worldStar(x)).length : 1;
  showModal(cert ? `
    <div class="starMoment"><svg viewBox="-110 -110 220 220" class="psStar" aria-hidden="true">
      ${Array.from({ length: 12 }, (_, i) => `<path d="M0,0 L${(Math.cos(i * 0.5236) * 108).toFixed(1)},${(Math.sin(i * 0.5236) * 108).toFixed(1)}" stroke="#ffe9a8" stroke-width="${i % 2 ? 2 : 4}" opacity=".5"/>`).join('')}
      <circle r="62" fill="#ffc94d" opacity=".18"/><path d="${starPath(0, 0, 70, 30)}" fill="url(#psG)" stroke="#fff6cf" stroke-width="4"/>
      <circle cx="-14" cy="-6" r="6" fill="#3a2600"/><circle cx="14" cy="-6" r="6" fill="#3a2600"/>
      <defs><radialGradient id="psG" cx="40%" cy="35%" r="70%"><stop offset="0" stop-color="#fff6cf"/><stop offset=".6" stop-color="#ffc94d"/><stop offset="1" stop-color="#e08a00"/></radialGradient></defs></svg>
      <div class="psTag">POWER STAR · ${nStars} / ${CAMP.data ? CAMP.data.worlds.length : 6}</div></div>
    <h2 style="text-align:center">⭐ ${slotName(w.id, slot)} beat the Ghost of ${WORLD_META[w.id] ? WORLD_META[w.id].name : 'the world'}!</h2>
    <div class="rewardLine"><span>Trial mean</span><b style="color:var(--mint)">${w.pool ? `${(mean / 10).toFixed(1)} ${ev ? EVENT_NOUN[w.mode.winEventClass] || 'events' : 'steps'} · ≥ ${w.pool.need}/8 ${raceBarText(w, w.pool.mult)}` : `${(mean / 10).toFixed(1)} ${ev ? '≥' : '≤'} bar ${(w.bar / 10).toFixed(1)}`}</b></div>
    <div class="sub" style="margin-top:8px">Certified buds are <b>frozen forever</b>: every post-certification training regime measured destroyed the certified transfer, so this brain is now a <b>growth node</b>. It can branch into the next world, run dailies and fight world ghosts, but it will never train again.</div>
    <div class="modalBtns"><button class="btn ghost" id="mWatch">▶ Watch the last trial race</button><button class="btn mint" id="mCancel">Onward</button></div>` : `
    <h2>👻 Not yet</h2>
    <div class="rewardLine"><span>Trial mean</span><b style="color:var(--coral)">${w.pool ? `${(mean / 10).toFixed(1)} ${ev ? EVENT_NOUN[w.mode.winEventClass] || 'events' : 'steps'} · fewer than ${w.pool.need}/8 ${raceBarText(w, w.pool.mult)}` : `${(mean / 10).toFixed(1)} vs bar ${(w.bar / 10).toFixed(1)}`}</b></div>
    <div class="sub" style="margin-top:8px">${w.gate ? 'The Trial is free and every attempt draws fresh tracks. Graduate every rung (train + 🔬 probe) first; a bud that graduated everything but still fails is a candidate for rebirth.' : 'The Trial is free and seeds rotate every attempt, but the bar is grind-proof: raise the bud on the rungs (or rebirth the slot for a fresh draw) and come back.'}</div>
    <div class="modalBtns"><button class="btn ghost" id="mWatch">▶ Watch the last trial race</button><button class="btn mint" id="mCancel">Back to training</button></div>`);
  $('mCancel').onclick = closeModal;
  $('mWatch').onclick = () => { closeModal(); replayLast(w, w.buds[slot], CAMP.last[`${w.id}:${slot}`]); };
}
async function replayLast(w, b, last) {
  const lr = await chGetLastRace();
  const track = await chGetTrack(last.track || lr.trackId || w.trial);
  const name = slotName(w.id, b.slot);
  const meta = { 0: { name, color: b.certified ? '#ffc94d' : '#4ef0b2' }, 1: { name: last.ghost ? (last.what === 'daily' || last.what === 'wager' ? '👻 Daily Ghost' : '👻 World Ghost') : 'Rival', color: '#c9d1e6' } };
  playReplay(lr, 0, { track, training: !!last.training, meta,
    world: { title: `${WORLD_META[w.id] ? WORLD_META[w.id].icon : '🌍'} ${wName(w.id)} · ${last.what === 'trial' ? 'Trial (last of 8)' : last.what === 'daily' ? 'Solo daily' : last.what === 'wager' ? 'Ghost wager' : last.what === 'ghost' ? 'World ghost' : last.what === 'm5' ? 'M5 exam' : 'Training'}`,
      intro: `${esc(name)} on ${wName(w.id)}: ${last.text.replace(/<[^>]+>/g, '')}`,
      onDone: () => { toast(`${last.text.replace(/<[^>]+>/g, '')}`, 2600); } } });
}

// ---- M5 (MirrorChapter) ----
async function renderM5(w, b, ch) {
  const me = RPC.from;
  let races = 0, passed = false;
  try { races = await call1(MC(), CSEL.mcRaces, ['address', 'uint32', 'uint32', 'uint8'], [me, ch.id, w.id, b.slot], 'uint32'); } catch (e) {}
  try { passed = await call1(MC(), CSEL.mcPassed, ['address', 'uint32', 'uint32', 'uint8'], [me, ch.id, w.id, b.slot], 'bool'); } catch (e) {}
  const host = $('m5State'); if (!host) return;
  const pairs = ch.pairsA.length - 1;   // the last pair is the held-out exam
  const block = Math.floor(races / 8);
  host.innerHTML = `Flash cards come in <b>8-race blocks</b> alternating a track and its mirror (block ${block + 1}, showing the ${block % 2 ? 'mirror' : 'original'} next).
    ${races} chapter races so far · exam: both held-out mirrors mean ≤ <b>${(ch.bar / 10).toFixed(1)}</b> · ${passed ? '<b style="color:var(--mint)">✓ exam passed (a reader!)</b>' : 'exam not passed yet'}
    <div style="display:flex;gap:6px;flex-wrap:wrap;align-items:center;margin-top:8px">
      pair <select id="m5Pair" class="fld" style="width:auto;padding:3px 6px">${Array.from({ length: pairs }, (_, i) => `<option value="${i}">${i + 1}</option>`).join('')}</select>
      <button class="btn cyan small" id="m5Train">Flash cards ×8</button>
      <button class="btn amber small" id="m5Exam">Take the mirror exam</button>
      <span class="rec" style="font-size:11.5px">Non-readers are re-imprinted by <b>rebirth</b> (the chapter record is per budding generation).</span></div>`;
  $('m5Train').onclick = async () => {
    $('m5Train').disabled = true;
    try {
      await sendTx('trainChapter', CSEL.mcTrain, ['uint32', 'uint32', 'uint8', 'uint256', 'uint32'], [ch.id, w.id, b.slot, Number($('m5Pair').value), 8], MC());
      SND.chime(); toast('📖 8 flash-card races done.');
      CAMP.last[`${w.id}:${b.slot}`] = { what: 'train', text: `📖 8 flash-card races on pair ${Number($('m5Pair').value) + 1}.`, replay: true, track: ch.pairsA[Number($('m5Pair').value)], training: true };
      await renderCampaignView($('worldsBody'));
    } catch (e) { $('m5Train').disabled = false; }
  };
  $('m5Exam').onclick = async () => {
    $('m5Exam').disabled = true;
    let rec;
    try { rec = await sendTx('passChapter', CSEL.mcPass, ['uint32', 'uint32', 'uint8'], [ch.id, w.id, b.slot], MC()); }
    catch (e) { $('m5Exam').disabled = false; return; }
    const lg = receiptLogs(rec, TOPIC.chapterPassed)[0];
    const a = lg ? logArgs(lg, ['uint8', 'uint32', 'uint32', 'bool']) : [b.slot, 0, 0, false];
    const ok = !!a[3];
    if (ok) SND.fanfare(); else SND.sad();
    CAMP.last[`${w.id}:${b.slot}`] = { what: 'm5', text: `📖 Mirror exam: ${(Number(a[1]) / 10).toFixed(1)} / ${(Number(a[2]) / 10).toFixed(1)} vs ${(ch.bar / 10).toFixed(1)} → ${ok ? '<b style="color:var(--mint)">a reader!</b>' : '<b style="color:var(--coral)">not a reader yet</b>'}`, replay: true, track: ch.pairsB[ch.pairsB.length - 1] };
    await renderCampaignView($('worldsBody'));
  };
}

// ---- world daily (WorldLoops.claimDaily, dailies v2) ----
// Owner ruling 2026-09-29: the campaign daily is TWO things. The SOLO daily
// (this card's button) pays the world's reward once a day for the objective;
// the GHOST race is a separate BYTES WAGER (renderWagerPanel below).
/// The solo daily's objective in words (WorldLoops.dailyTarget, 2026-10-04:
/// racing = finish within a multiple of the day's optimal time; EVENT_COUNT =
/// an event minimum; 0 = finish / >= 1 event).
function dailyObjective(w) {
  const d = w.daily || {}, t = Number(d.target || 0), ev = w.mode.winCondition === 2;
  if (ev) return `≥ ${t || 1} ${EVENT_NOUN[w.mode.winEventClass] || 'events'}`;
  if (!t) return 'finish';
  return `finish within ${(t / 10000).toFixed(2)}× the optimal time${d.targetTicks ? ` (≤ ${d.targetTicks} ticks today)` : ''}`;
}
function renderWorldDailyCard(w) {
  const d = w.daily, r = BigInt(d.reward || 0);
  return renderDailyCard($('wlDailyCard'), {
    loops: WL(), space: 1, dw: w.id, worldId: w.id, spec: d.spec, day: d.day, ghost: 0n, legacyIdx: d.rungIdx, solo: true,
    noGhostWhy: 'the same maze and the same race for everyone today; the ghost race is the wager below',
    base: `+${r} 🪙`, baseWhat: dailyObjective(w),
    claimedBase: d.claimed, canRoll: true,
  });
}
async function runWorldDaily(w, slot) {
  const btn = $('runDaily'); if (btn) btn.disabled = true;
  let rec;
  try { rec = await sendTx('claimDaily', CSEL.wlClaimDaily, ['uint32', 'uint8'], [w.id, slot], WL()); }
  catch (e) { if (btn) btn.disabled = false; return; }
  const lg = receiptLogs(rec, TOPIC.dailyRun)[0];
  const a = lg ? logArgs(lg, ['uint8', 'uint32', 'uint256', 'bool', 'uint16', 'bool']) : [slot, 0, 0, false, 0, false];
  const achieved = !!a[3], steps = Number(a[4]), paid = !!a[5], track = Number(a[2]) || w.daily.track;
  // a timed daily (WorldLoops.dailyTarget on a racing world): finish ticks vs today's target
  const tl = receiptLogs(rec, TOPIC.dailyTimed)[0];
  const timed = tl ? logArgs(tl, ['uint32', 'uint16', 'uint16']) : null;
  const missed = !achieved ? (timed && Number(timed[1]) ? `<b style="color:var(--coral)">too slow</b> (${Number(timed[1])} ticks, target ≤ ${Number(timed[2])})`
    : w.mode.winCondition === 2 && Number(w.daily.target || 0) > 1 ? `<b style="color:var(--coral)">not enough</b> (needs ${dailyObjective(w)})`
      : '<b style="color:var(--coral)">DNF</b>') : '';
  const monday = TREASURY() ? await call1(TREASURY(), SEL.trIsMonday, ['uint256'], [nowChain()], 'bool').catch(() => false) : false;
  if (achieved) SND.fanfare(); else SND.sad();
  CAMP.last[`${w.id}:${slot}`] = { what: 'daily', track, replay: true,
    text: `📅 Solo daily: ${achieved ? `<b style="color:var(--mint)">achieved</b>${w.mode.winCondition === 2 ? '' : ` in ${steps} steps${timed ? ` (target ≤ ${Number(timed[2])})` : ''}`}` : missed}${paid ? ` · +${w.daily.reward} 🪙` : achieved ? ' · already paid today' : ''}${achieved && monday ? ' · 💵 entered the Monday pot' : ''}` };
  CAMP.slot = slot;
  await refreshPet().catch(() => {}); renderPetPanel();
  await renderWorlds();
  replayLast(w, w.buds[slot], CAMP.last[`${w.id}:${slot}`]);
}

// ---- the GHOST WAGERS (WorldLoops; owner rulings 2026-09-29 + 2026-10-03) ----
// Two BYTES wagers per world, ONE model: the DAILY wager (today's maze vs the
// daily ghost: commitDailyWager / settleDailyWager) and the TRIAL-TRACK wager
// (the trial track vs the world ghost: challengeWorldGhost / settleWorldGhost).
// Double or nothing: stake 1..the daily reward, BURNED at commit; a WIN mints
// 2 x stake (a max-stake win = 2 x the daily reward), a LOSS pays nothing.
// One try per wallet per world per day each. The seed is
// keccak(blockhash(target), you, world, day): the target block is in the
// future at commit, so nobody can pre-simulate the race and bet only on wins.
// Settle within 256 blocks of the seed block (anyone may): after that the
// wager is FORFEITED (no re-arm: a re-arm would be a free reroll).
function wagerObj(c) {
  return { worldId: Number(c[1]), day: Number(c[2]), targetBlock: Number(c[3]), maxTicks: Number(c[4]), stake: BigInt(c[5]),
    ghost: BigInt(c[6]), frozen: BigInt(c[7]), track: Number(c[8]) };
}
async function readWager() {
  try {
    const c = await RPC.call(WL(), CSEL.wlWagers, ['address'], [RPC.from], WAGER_T);
    return c[0] ? wagerObj(c) : null;
  } catch (e) { return null; }
}
async function readGhostCommit() {
  try {
    const c = await RPC.call(WL(), CSEL.wlGhostCommits, ['address'], [RPC.from], WAGER_T);
    return c[0] ? wagerObj(c) : null;
  } catch (e) { return null; }
}
async function blockNow() { try { const n = parseInt(await RPC.rpc('eth_blockNumber', []), 16); return Number.isFinite(n) ? n : null; } catch (e) { return null; } }
async function renderWagerPanel(w, b) {
  const host = $('wlWagerPanel'); if (!host) return;
  const d = w.daily, cw = CAMP.data.wager, r = BigInt(d.reward || 0);
  const res = (CAMP.wagerRes || {})[`${w.id}:${d.day}`];
  const ev = w.mode.winCondition === 2;
  const head = `<div style="display:flex;gap:8px;align-items:baseline;flex-wrap:wrap"><b>🎲 Ghost wager</b>
    <span class="rec" style="font-size:12px;color:var(--ink-dim)">· head-to-head vs ${d.ghost ? `<b>${ghostName(d.ghost)}</b>` : 'the daily ghost'} on today's maze · one try per world per day</span></div>
    <div class="rec" style="font-size:12px;color:var(--ink-dim);margin-top:3px">Double or nothing. Win (${ev ? 'strictly more events than the ghost' : 'finish ahead of the ghost'}) pays <b style="color:var(--amber)">2× stake</b>; lose and the stake is <b style="color:var(--coral)">burned</b>. The race seed is a future block's hash, fixed when you commit: nobody can pre-run it.
      Max stake <b>${d.maxStake}</b> 🪙 (the daily reward, so a max-stake win pays <b>${2 * d.maxStake}</b> 🪙 = 2× the daily). Settle within ${BLOCKHASH_WINDOW} blocks or the wager is forfeited.</div>`;
  let body;
  if (!d.ghost) body = `<div class="rec" style="margin-top:6px">No daily ghost is registered for ${wName(w.id)}, so there is no wager here today.</div>`;
  else if (cw && cw.worldId === w.id) {
    const bn = await blockNow();
    const ready = bn === null || bn > cw.targetBlock;
    body = `<div class="kv" style="margin-top:8px">
        <div class="stat"><span class="k">Stake (burned)</span><span class="v" style="color:var(--coral)">${cw.stake} 🪙</span></div>
        <div class="stat"><span class="k">Win pays</span><span class="v" style="color:var(--amber)">${cw.stake * WAGER_WIN_MULT} 🪙</span></div>
        <div class="stat"><span class="k">Seed block</span><span class="v">#${cw.targetBlock}</span><span class="rec" style="font-size:11px">${bn === null ? '' : ready ? `mined (now #${bn})` : `now #${bn} · ${cw.targetBlock - bn + 1} to go`}</span></div>
      </div>
      <div class="rewardLine" style="margin-top:6px"><span>⏳ <b>Pending</b>: your bud's brain was snapshotted at commit (frozen until settle). Anyone may settle once the seed block is mined; settle within ${BLOCKHASH_WINDOW} blocks of it or the wager is forfeited.</span>
      <button class="btn amber small" id="wgSettle">${ready ? 'Settle now' : 'Mine & settle'}</button></div>`;
  } else if (cw) body = `<div class="rec" style="margin-top:6px">Settle your pending wager on <b>${wName(cw.worldId)}</b> first (one pending wager per wallet). <button class="btn amber small" id="wgSettle">Settle it</button></div>`;
  else if (d.wagered) body = res ? wagerResultHtml(res)
    : `<div class="rec" style="margin-top:6px"><span class="chipTag">✓ today's wager used</span> Come back tomorrow for a new maze and a new try.</div>`;
  else if (!d.maxStake) body = `<div class="rec" style="margin-top:6px">This world's daily pays no reward, so its wager is closed (max stake = the daily reward).</div>`;
  else body = `<div class="rewardLine" style="margin-top:8px"><span>Stake <input type="number" id="wgStake" min="${WAGER_MIN}" max="${d.maxStake}" value="${Math.min(10, d.maxStake)}" class="fld" style="width:74px;display:inline-block"> 🪙
      <span class="rec" id="wgPreview" style="font-size:12px"></span></span>
      <button class="btn amber small" id="wgCommit" ${b.exists ? '' : 'disabled'}>Commit wager</button></div>
      <div class="rec" style="font-size:11.5px;color:var(--ink-dim)">You have ${PET.bytes} 🪙. Stakes ${WAGER_MIN}–${d.maxStake}.</div>`;
  host.innerHTML = `<div class="card wagerCard" style="padding:12px 14px;margin-top:10px;background:var(--card2);border-left:3px solid var(--amber)">${head}${body}</div>`;
  const pv = () => { const v = Math.floor(Number($('wgStake').value) || 0); $('wgPreview').innerHTML = v >= WAGER_MIN && v <= d.maxStake ? `win → <b style="color:var(--amber)">${2 * v}</b> back (+${v}) · lose → <b style="color:var(--coral)">−${v}</b> burned` : `stake ${WAGER_MIN}–${d.maxStake}`; };
  if ($('wgStake')) { $('wgStake').oninput = pv; pv(); }
  if ($('wgCommit')) $('wgCommit').onclick = () => commitDailyWagerFlow(w, b.slot, Number($('wgStake').value), d.maxStake);
  if ($('wgSettle')) $('wgSettle').onclick = () => settleDailyWagerFlow();
  if ($('wgReplay')) $('wgReplay').onclick = () => replayLast(w, w.buds[res.slot] || b, { what: 'wager', ghost: true, track: res.track, text: res.text });
}
function wagerResultHtml(res) {
  return `<div class="rewardLine" style="margin-top:8px"><span>${res.won
    ? `🏆 <b style="color:var(--mint)">You beat the ghost!</b> +${res.payout} 🪙 (2× your ${res.stake} stake)`
    : res.expired ? `⌛ <b style="color:var(--coral)">Forfeited.</b> The seed block aged out of the ${BLOCKHASH_WINDOW}-block window before anyone settled: ${res.stake} 🪙 burned`
      : `👻 <b style="color:var(--coral)">The ghost won.</b> ${res.stake} 🪙 burned`}
    <span class="rec" style="font-size:11px;color:var(--ink-dim)">${res.expired ? '' : `· seed ${res.seed}`}</span></span>
    ${res.expired ? '' : '<button class="btn ghost small" id="wgReplay">▶ Replay</button>'}</div>`;
}
async function commitDailyWagerFlow(w, slot, stake, maxStake) {
  stake = Math.floor(stake);
  if (!(stake >= WAGER_MIN && stake <= maxStake)) { toast(`Stake ${WAGER_MIN}–${maxStake} BYTES (the max is this world's daily reward).`); return; }
  if (PET.bytes < stake) { toast(`🎲 You need ${stake} BYTES to stake (you have ${PET.bytes}). The solo daily pays BYTES.`); return; }
  const btn = $('wgCommit'); if (btn) btn.disabled = true;
  try { await sendTx('commitDailyWager', CSEL.wlCommitWager, ['uint32', 'uint8', 'uint256'], [w.id, slot, stake], WL()); }
  catch (e) { if (btn) btn.disabled = false; return; }
  SND.chime();
  toast(`🎲 ${stake} BYTES burned and committed. The race seed is the hash of a block that does not exist yet…`, 2600);
  await refreshPet().catch(() => {}); renderPetPanel();
  await renderWorlds();
}
async function settleDailyWagerFlow() {
  const c = await readWager();
  if (!c) { toast('No daily wager pending.'); return; }
  const w = CAMP.data.worlds[c.worldId - 1];
  await waitPastBlock(c.targetBlock);
  let rec;
  try { rec = await sendTx('settleDailyWager', CSEL.wlSettleWager, ['address'], [RPC.from], WL()); } catch (e) { return; }
  const lg = receiptLogs(rec, TOPIC.wagerSettled)[0];
  const a = lg ? logArgs(lg, ['uint32', 'uint256', 'bool', 'uint256', 'uint32', 'bool']) : [c.day, c.stake, false, 0n, 0, false];
  const won = !!a[2], payout = BigInt(a[3]), stake = BigInt(a[1]), expired = !!a[5];
  const slot = (w.buds.find(x => x.exists) || { slot: 0 }).slot;
  const res = { won, payout, stake, expired, seed: Number(a[4]), track: c.track, slot: CAMP.slot !== null && CAMP.slot !== undefined ? CAMP.slot : slot,
    text: won ? `🎲 Ghost wager: WON · +${payout} 🪙` : expired ? `⌛ Ghost wager: forfeited (seed block aged out) · ${stake} 🪙 burned` : `🎲 Ghost wager: lost · ${stake} 🪙 burned` };
  CAMP.wagerRes = CAMP.wagerRes || {};
  CAMP.wagerRes[`${c.worldId}:${c.day}`] = res;
  if (won) SND.fanfare(); else SND.sad();
  toast(res.text, 2600);
  await refreshPet().catch(() => {}); renderPetPanel();
  await renderWorlds();
  if (!expired) replayLast(w, w.buds[res.slot], { what: 'wager', ghost: true, track: res.track, text: res.text });
}

// ---- the TRIAL-TRACK ghost wager (WorldLoops.challengeWorldGhost / settleWorldGhost) ----
// The daily wager's model on the world's trial track (see the GHOST WAGERS note above).
async function challengeWorldGhostFlow(w, slot, stake, maxStake) {
  stake = Math.floor(stake);
  if (!(stake >= WAGER_MIN && stake <= maxStake)) { toast(`Stake ${WAGER_MIN}–${maxStake} BYTES (the max is this world's daily reward).`); return; }
  if (PET.bytes < stake) { toast(`👻 You need ${stake} BYTES to stake (you have ${PET.bytes}). World dailies pay BYTES.`); return; }
  try {
    await sendTx('challengeWorldGhost', CSEL.wlChallenge, ['uint32', 'uint8', 'uint256'], [w.id, slot, stake], WL());
  } catch (e) { return; }
  toast(`👻 ${stake} BYTES burned and committed. The dice lock in 4 blocks…`, 2200);
  await settleWorldGhostFlow();
}
async function settleWorldGhostFlow() {
  const c = await readGhostCommit();
  if (!c) { toast('No trial-track wager pending.'); return; }
  const w = CAMP.data.worlds[c.worldId - 1];
  await waitPastBlock(c.targetBlock);
  let rec;
  try { rec = await sendTx('settleWorldGhost', CSEL.wlSettle, ['address'], [RPC.from], WL()); } catch (e) { return; }
  const lg = receiptLogs(rec, TOPIC.ghostSettled)[0];
  const a = lg ? logArgs(lg, ['uint32', 'uint256', 'bool', 'uint256', 'uint32', 'bool']) : [c.day, c.stake, false, 0n, 0, false];
  const won = !!a[2], payout = BigInt(a[3]), stake = BigInt(a[1]), expired = !!a[5];
  const slot = CAMP.slot !== null && CAMP.slot !== undefined ? CAMP.slot : (w.buds.find(x => x.exists) || { slot: 0 }).slot;
  if (won) SND.fanfare(); else SND.sad();
  CAMP.last[`${w.id}:${slot}`] = { what: 'ghost', ghost: true, track: w.trial, replay: !expired,
    text: `👻 Trial-track wager: ${won ? `<b style="color:var(--mint)">WON</b> · +${payout} 🪙 (2× stake)` : expired ? '<b style="color:var(--coral)">forfeited</b> (seed block aged out)' : '<b style="color:var(--coral)">lost</b>'} · stake ${stake} 🪙 burned at commit` };
  CAMP.slot = slot;
  await refreshPet().catch(() => {}); renderPetPanel();
  await renderWorlds();
  if (!expired) replayLast(w, w.buds[slot], CAMP.last[`${w.id}:${slot}`]);
}

// ============================================================ lineage tree
async function renderLineageView(body) {
  body.innerHTML = `<div class="card" style="padding:16px"><div class="rec" style="color:var(--ink-dim)">🌳 Growing your tree…</div></div>`;
  const d = await loadCampaign();
  // nodes: every live bud (current occupant of a slot); edges from its latest Budded parent
  const nodes = new Map();   // key -> {label, kind, children:[]}
  const roots = new Map();
  const keyOf = (carId) => BigInt(carId).toString();
  for (const w of d.worlds) for (const b of w.buds) if (b.exists) nodes.set(keyOf(b.carId), { w, b, children: [] });
  const orphans = [];
  for (const [k, n] of nodes) {
    const p = n.b.parent === null ? null : BigInt(n.b.parent);
    if (p === null) { orphans.push(n); continue; }
    if (nodes.has(p.toString())) nodes.get(p.toString()).children.push(n);
    else if (p < 1n << 64n) { if (!roots.has(Number(p))) roots.set(Number(p), []); roots.get(Number(p)).push(n); }
    else orphans.push(n);
  }
  const nodeHtml = (n) => {
    const { w, b } = n;
    const cls = b.certified ? 'grow' : 'leaf';
    const best = bestOf(w, b.history);
    return `<li><span class="treeNode ${cls}" title="${b.certified ? 'Certified: a growth node (can branch)' : 'Leaf: uncertified (cannot bear buds)'}">${b.certified ? '⭐' : '🍃'} ${slotName(w.id, b.slot)}
      <span style="font-weight:600;color:var(--ink-dim);font-size:11px">${WORLD_META[w.id] ? WORLD_META[w.id].name : ''} · ${b.races}r${best !== null ? ` · best ${(best / 10).toFixed(1)}` : ''}</span></span>
      ${n.children.length ? `<ul>${n.children.map(nodeHtml).join('')}</ul>` : ''}</li>`;
  };
  const pets = [...new Set([...d.pets, ...roots.keys()])];
  const treeHtml = pets.map(pid => `<li><span class="treeNode root">🐾 ${esc(d.petNames[pid] || 'Pet #' + pid)} <span style="font-weight:600;color:var(--ink-dim);font-size:11px">#${pid}</span></span>
      ${(roots.get(pid) || []).length ? `<ul>${roots.get(pid).map(nodeHtml).join('')}</ul>` : ''}</li>`).join('')
    + (orphans.length ? `<li><span class="treeNode">❔ parent not in this wallet</span><ul>${orphans.map(nodeHtml).join('')}</ul></li>` : '');
  const nBud = nodes.size, nCert = [...nodes.values()].filter(n => n.b.certified).length;
  body.innerHTML = `<div class="card treeWrap">
    <div class="gx" id="gxConst" style="margin-bottom:12px">${constellationSvg(d)}</div>
    <div style="display:flex;gap:10px;align-items:center;flex-wrap:wrap;margin-bottom:10px">
      <b style="font-size:15px">🌳 Your lineage</b>
      <span class="treeNode root" style="font-size:11px">🐾 pet (root)</span>
      <span class="treeNode grow" style="font-size:11px">⭐ certified · can branch</span>
      <span class="treeNode leaf" style="font-size:11px">🍃 leaf · the line ends here</span>
      <span class="rec" style="margin-left:auto;font-size:12px;color:var(--ink-dim)">${nBud} buds · ${nCert} growth nodes</span></div>
    ${nBud || pets.length ? `<details class="wListFold"><summary>Tree (text view)</summary><ul class="tree" style="margin-top:8px">${treeHtml}</ul></details>` : `<div class="rec">No pets or buds yet.</div>`}
    <div class="rec" style="font-size:11.5px;color:var(--ink-dim);margin-top:10px">Each slot shows its current bud; a rebirth replaces the node in place (same slot, new draw).</div></div>`;
  mountStarfield($('gxConst'), 0.7);
}
window.renderCampaignView = renderCampaignView;
window.renderLineageView = renderLineageView;

// ============================================================ dailies v2
// World + community dailies (2026-09-28, research/DEV-NOTES.md "World +
// community dailies v2"): every day a fresh MAZE in the world's own style
// (WorldDailyMaze rolls it from (space, world, day): campaign space 1 via
// WorldLoops, community space 2 via CommunityLoops). COMMUNITY dailies race it
// HEAD-TO-HEAD against the world's daily GHOST (contact on, Lane Blotto, bud
// eps 4 vs ghost eps 3) with two pot-paid tiers: BASE (finish / >= 1 event)
// and GHOST (beat it / strictly more events). CAMPAIGN dailies (owner ruling
// 2026-09-29) are SOLO; their ghost race is the separate BYTES wager
// (renderWagerPanel: commit-reveal on a future blockhash).
const DSEL = {
  rollDaily: 'd6e17588', dailyGhostOf: '498dae0a', dailyMaze: 'b62b6491', ghostClaimed: 'f724d6b2',
  wlMazeSpec: '4dbcc552',
  wdmDailyOf: 'ee4804c4', wdmAliasOf: 'a2a923e0',
};
const DTOPIC = {
  ghostRun: '0x6ab391c8bcec10e4b69b95054a7703ce2e5515c52c04a543f2e8e6c7ddfc4609', // DailyGhostRun(address,uint32,uint32,uint256,bool,uint256)
};
const MAZE_FIELDS = ['w', 'h', 'openPct', 'goo', 'gooOffLine', 'boosts', 'crates', 'hurdles', 'items', 'deposits', 'plots', 'reservedClass', 'reservedCount', 'maxTicks'];
function mazeSpecObj(t) { const o = {}; MAZE_FIELDS.forEach((f, i) => { o[f] = f === 'gooOffLine' ? !!t[i] : Number(t[i] || 0); }); return o; }
const mazeSpecTuple = (o) => MAZE_FIELDS.map(f => (f === 'gooOffLine' ? !!(o && o[f]) : Number((o && o[f]) || 0)));
/// The six campaign styles (script/DailySpecs.sol), offered as community presets.
const MAZE_PRESETS = {
  movement: { label: '🏁 Movement (11×11 maze, goo + boosts)', spec: { w: 11, h: 11, openPct: 40, goo: 3, boosts: 2 } },
  venturi: { label: '💨 Venturi (13×13, boost runs, goo off the line)', spec: { w: 13, h: 13, openPct: 35, goo: 4, gooOffLine: true, boosts: 4 } },
  jumping: { label: '🦘 Jumping (hurdles across corridors; needs 0xE0 declared)', spec: { w: 11, h: 11, openPct: 30, goo: 2, boosts: 1, hurdles: 2 } },
  shooting: { label: '🎯 Shooting (crates on the line; needs 0xF0 declared)', spec: { w: 11, h: 11, openPct: 40, goo: 2, boosts: 1, crates: 3 } },
  delivery: { label: '📦 Delivery (item → deposit; carry worlds)', spec: { w: 11, h: 11, openPct: 40, goo: 1, items: 2, deposits: 2, maxTicks: 60 } },
  farm: { label: '🌾 Farm (plots beside the line; needs 0xD0 declared)', spec: { w: 11, h: 11, openPct: 40, goo: 1, plots: 5, maxTicks: 40 } },
};
const DG_NAMES = ['solo (no ghost)', 'the Inverted Ghost\'s BRAIN ghost', 'a frozen snapshot of the creator\'s bud'];
/// DailyMazeLib.validate (the ONE spec gate) — client-side hint only; the
/// registry enforces it (BadDailies).
function mazeSpecValid(s, m, requireDeclared) {
  if (!s.w) return true;
  // FAMILY DRAW (w == 1, h = family; DailyMazeLib._validFamily): ENGINE.worldMaze.validate is the mirror
  if (s.w === 1) return typeof ENGINE === 'undefined' || !ENGINE.worldMaze || ENGINE.worldMaze.validate(s, m.winCondition, m.winEventClass, !!m.carryEnabled, m.tileClasses || [], requireDeclared);
  if (s.w < 7 || s.h < 7 || s.w > 13 || s.h > 13 || s.openPct < 25 || s.openPct > 60 || s.goo > 6 || s.boosts > 4) return false;
  if (s.hurdles > 3 || s.plots > 8 || s.crates + s.hurdles + s.items + s.deposits > 6 || s.maxTicks > 100) return false;
  if ((s.items === 0) !== (s.deposits === 0) || (s.items && !m.carryEnabled)) return false;
  if (m.winCondition === 2 && ((m.winEventClass === 3 && !s.items) || (m.winEventClass === 2 && !s.plots) || (m.winEventClass === 0 && !s.crates))) return false;
  if (requireDeclared) {
    const has = (b) => Array.from(m.tileClasses || []).includes(b);
    if ((s.crates && !has(0xF0)) || (s.hurdles && !has(0xE0)) || (s.items && !(has(0x90) && has(0xA0))) || (s.plots && !has(0xD0))) return false;
  }
  return true;
}
function mazeLine(s) {
  if (!s || !s.w) return 'the rung rotation (no daily maze)';
  if (s.w === 1) {   // FAMILY DRAW: a fresh track from the world's own family (WorldFamilyGen)
    const fam = ['', 'flow track', 'venturi ring', 'hurdle flow track', 'crate flow track', 'delivery lane ladder', 'farm field'][s.h] || `family ${s.h}`;
    return `today's ${fam} (fresh draw of the world's own tracks)` + (s.maxTicks ? ` · ${s.maxTicks} ticks` : '');
  }
  const parts = [`${s.w}×${s.h} maze`, `${s.openPct}% open`];
  if (s.goo) parts.push(`${s.goo} goo${s.gooOffLine ? ' (off the line)' : ''}`);
  if (s.boosts) parts.push(`${s.boosts} boost`);
  if (s.crates) parts.push(`${s.crates} crate`);
  if (s.hurdles) parts.push(`${s.hurdles} hurdle`);
  if (s.items) parts.push(`${s.items} item → ${s.deposits} deposit`);
  if (s.plots) parts.push(`${s.plots} plot`);
  if (s.maxTicks) parts.push(`${s.maxTicks} ticks`);
  return parts.join(' · ');
}
/// CommunityLoops.tierPayoutFor (pure mirror): the tier's slice and cap scaled
/// by multBps, minus what the wallet already took today, capped by the budget.
function tierPayout(pot, claimBps, claimCap, multBps, already, left) {
  pot = BigInt(pot || 0); claimCap = BigInt(claimCap || 0); already = BigInt(already || 0); left = BigInt(left || 0);
  let want = pot * BigInt(claimBps) / 10000n * BigInt(multBps) / 10000n;
  if (claimCap !== 0n) { const cap = claimCap * BigInt(multBps) / 10000n; if (want > cap) want = cap; }
  let pay = want > already ? want - already : 0n;
  if (pay > left) pay = left;
  return pay;
}
const DMAZE_ADDR = {};
async function dailyMazeOf(loops) {
  if (DMAZE_ADDR[loops] === undefined) DMAZE_ADDR[loops] = await call1(loops, DSEL.dailyMaze, [], [], 'address').catch(() => null);
  return DMAZE_ADDR[loops];
}
/// Today's maze for (loops, dailies world): rolled on chain -> the stored
/// track; not rolled yet -> a deterministic PREVIEW (ENGINE.worldMaze, the
/// byte-exact WorldMazeGen port) that the first claim / roll will store.
async function loadDailyTrack(loops, space, dw, spec, day) {
  const out = { spec, rolled: false, ok: false, trackId: 0, track: null, preview: null, alias: null };
  if (!spec || !spec.w) return out;
  const dm = await dailyMazeOf(loops);
  if (dm && !/^0x0+$/.test(dm)) {
    try {
      const r = await rcall(dm, DSEL.wdmDailyOf, ['address', 'uint32', 'uint32'], [loops, dw, day], ['bool', 'bool', 'uint256']);
      out.rolled = r[0]; out.ok = r[1]; out.trackId = Number(r[2]);
      if (out.rolled && out.ok) {
        out.track = await chGetTrack(out.trackId);
        out.alias = await call1(dm, DSEL.wdmAliasOf, ['address', 'uint32', 'uint32'], [loops, dw, day], 'uint8').catch(() => null);
      }
    } catch (e) {}
  }
  if (!out.rolled && await ensureEngine() && ENGINE.worldMaze) {
    const r = ENGINE.worldMaze.roll(space, dw, day, spec);
    if (r.ok) out.preview = { w: r.w, h: r.h, tiles: Array.from(r.tiles), alias: r.aliasPct };
  }
  return out;
}
/// Tile colours shared by the maze canvases (raw TileTable bytes).
function tileColor(b) {
  if (b === 0xF0 || b === 0xF1) return '#c77b3a';        // crate
  if (b === 0xE0) return '#b48bff';                       // hurdle
  if (b === 0x90) return '#ffd166';                       // item
  if (b === 0xA0) return '#59d5ff';                       // deposit
  if (b === 0xD0) return '#4caf50';                       // plot
  if ((b & 0x0F) === 0 && b >= 0x50 && b <= 0xC0) return '#3a4a7a'; // reserved inert class
  if (b & 1) return '#0b1020';
  if (b & 4) return '#4ef0b2';
  if (b & 8) return '#8fb8ff';
  if (b & 2) return '#7a5c2e';
  if ((b >> 4) >= 3) return '#e0b030';                    // boost pad
  return '#2a3768';
}
function drawTilesTo(cv, w, h, tiles, maxW, maxH) {
  if (!cv) return;
  const ts = Math.max(8, Math.min(Math.floor((maxW || 300) / w), Math.floor((maxH || 240) / h), 26));
  cv.width = w * ts; cv.height = h * ts;
  const cx = cv.getContext('2d');
  cx.fillStyle = '#070b18'; cx.fillRect(0, 0, cv.width, cv.height);
  for (let y = 0; y < h; y++) for (let x = 0; x < w; x++) {
    const b = tiles[y * w + x];
    cx.fillStyle = tileColor(b);
    cx.fillRect(x * ts, y * ts, ts - 1, ts - 1);
    const glyph = b === 0xF0 ? '▣' : b === 0xE0 ? '≡' : b === 0x90 ? '◆' : b === 0xA0 ? '▼' : b === 0xD0 ? '✿' : (b & 4) ? '⚑' : (b & 8) && !(b & 1) ? '▲' : '';
    if (glyph && ts >= 12) { cx.fillStyle = '#0b1020'; cx.font = `${Math.floor(ts * 0.62)}px sans-serif`; cx.textAlign = 'center'; cx.textBaseline = 'middle'; cx.fillText(glyph, x * ts + ts / 2, y * ts + ts / 2 + 1); }
  }
}
const rawTilesOf = (track) => { const b = []; for (let y = 0; y < track.h; y++) for (let x = 0; x < track.w; x++) b.push(track.grid[y][x].rbyte); return b; };
const MAZE_LEGEND = `<div class="rec" style="font-size:11px;color:var(--ink-dim);margin-top:4px;line-height:1.6">
  <span style="color:#8fb8ff">▲ start</span> · <span style="color:#4ef0b2">⚑ finish</span> · <span style="color:#e0b030">■ boost</span> · <span style="color:#a07a3e">■ goo</span> ·
  <span style="color:#c77b3a">▣ crate</span> · <span style="color:#b48bff">≡ hurdle</span> · <span style="color:#ffd166">◆ item</span> · <span style="color:#59d5ff">▼ deposit</span> · <span style="color:#4caf50">✿ plot</span></div>`;
/// Render the "today's daily" card into `host`. ctx: { loops, space, dw, worldId,
/// spec, ghost (carId, 0 = solo), ghostLabel, base, ghostTier, claimedBase,
/// claimedGhost, day, canRoll, legacyTrack, extra }.
async function renderDailyCard(host, ctx) {
  if (!host) return;
  const cvId = `dm${ctx.space}_${ctx.worldId}`;
  const dt = await loadDailyTrack(ctx.loops, ctx.space, ctx.dw, ctx.spec, ctx.day);
  ctx.dt = dt;
  const trackLine = !ctx.spec || !ctx.spec.w ? `today's course: rung R${(ctx.legacyIdx || 0) + 1} (no daily maze registered)`
    : dt.rolled ? (dt.ok ? `today's maze: track #${dt.trackId}${dt.alias !== null ? ` · aliasing ${dt.alias}%` : ''} (rolled on chain, identical for everyone)`
      : 'no valid maze could be rolled today: the rung rotation runs instead')
    : `today's maze (preview${dt.preview ? `, aliasing ${dt.preview.alias}%` : ''}): the first claim or roll stores it on chain`;
  const tiers = ctx.solo ? `<div class="kv" style="margin-top:8px">
      <div class="stat"><span class="k">Daily reward</span><span class="v">${ctx.base}</span><span class="rec" style="font-size:11px">${ctx.claimedBase ? '✓ claimed today' : ctx.baseWhat}</span></div>
    </div>` : `<div class="kv" style="margin-top:8px">
      <div class="stat"><span class="k">Base tier</span><span class="v">${ctx.base}</span><span class="rec" style="font-size:11px">${ctx.claimedBase ? '✓ claimed today' : ctx.baseWhat}</span></div>
      <div class="stat"><span class="k">👻 Ghost tier</span><span class="v" style="color:${ctx.ghost ? 'var(--amber)' : 'var(--ink-dim)'}">${ctx.ghost ? ctx.ghostTier : '—'}</span><span class="rec" style="font-size:11px">${ctx.ghost ? (ctx.claimedGhost ? '✓ claimed today' : ctx.ghostWhat) : 'no ghost: solo daily'}</span></div>
    </div>`;
  host.innerHTML = `<div class="card dailyCard" style="padding:12px 14px;margin-top:12px;background:var(--card2)">
    <div style="display:flex;gap:14px;flex-wrap:wrap;align-items:flex-start">
      <div style="flex:0 0 auto">${dt.track || dt.preview ? `<canvas id="${cvId}" style="display:block;border-radius:8px"></canvas>${MAZE_LEGEND}` : ''}</div>
      <div style="flex:1;min-width:220px">
        <b>📅 Today's daily</b> <span class="rec" style="font-size:12px;color:var(--ink-dim)">· day ${ctx.day}</span>
        <div class="rec" style="font-size:12.5px;margin-top:4px">${trackLine}</div>
        <div class="rec" style="font-size:12px;color:var(--ink-dim)">style: ${mazeLine(ctx.spec)}</div>
        <div class="rec" style="font-size:12.5px;margin-top:6px">${ctx.solo ? `🏁 <b>Solo</b>: ${ctx.noGhostWhy}` : ctx.ghost ? `👻 <b>Head-to-head</b> vs ${ctx.ghostLabel} <span class="rec" style="font-size:11px;color:var(--ink-dim)">(contact on, Lane Blotto duels; the ghost's duel brains are inherited and frozen)</span>` : `🏁 <b>Solo</b> daily: ${ctx.noGhostWhy || 'no daily ghost'}`}</div>
        ${tiers}
        ${ctx.extra || ''}
        ${!dt.rolled && ctx.spec && ctx.spec.w && ctx.canRoll ? `<button class="btn ghost small" id="${cvId}Roll" style="margin-top:8px" title="Permissionless: rolls today's maze on chain (the first claim does it too)">🎲 Roll today's maze on chain</button>` : ''}
      </div></div></div>`;
  const cv = $(cvId);
  if (dt.track) drawTilesTo(cv, dt.track.w, dt.track.h, rawTilesOf(dt.track), 260, 260);
  else if (dt.preview) drawTilesTo(cv, dt.preview.w, dt.preview.h, dt.preview.tiles, 260, 260);
  if ($(cvId + 'Roll')) $(cvId + 'Roll').onclick = async () => {
    $(cvId + 'Roll').disabled = true;
    try { await sendTx('rollDaily', DSEL.rollDaily, ['uint32'], [ctx.worldId], ctx.loops); SND.chime(); toast('🎲 Today\'s maze is stored on chain.'); await renderDailyCard(host, ctx); }
    catch (e) { $(cvId + 'Roll').disabled = false; }
  };
  return dt;
}
/// The paid tiers after a claimDaily (DailyGhostRun is emitted only with a ghost).
function dailyGhostResult(rec) {
  const lg = receiptLogs(rec, DTOPIC.ghostRun)[0];
  if (!lg) return null;
  const a = logArgs(lg, ['uint32', 'uint256', 'bool', 'uint256']);
  return { ghost: BigInt(a[1]), beat: !!a[2], paid: BigInt(a[3]) };
}
const ghostName = (id) => {
  const k = BigInt(id || 0).toString();
  const star = { [0x57A00001]: '⭐ the Ladder founder', [0x57A00002]: '⭐ the Ring founder', [0x57A00003]: '⭐ the Balanced founder' }[Number(id)];
  return star || (CAMP.budNames && CAMP.budNames.get(k)) || `car ${shortId(id)}`;
};

// ============================================================ community worlds
// WorldRegistry (permissionless: a world is a bundle of YOUR Workshop tracks)
// + CommunityCampaign (the same bud/train/Trial loop, free budding) +
// CommunityLoops (creator-set dailies: fee-funded pot, never minted).
const XSEL = {
  // WorldRegistry
  wrCount: '7bb66481', wrSpec: '24336b5a', wrKind: '412da568', wrMode: '755d5905', wrRules: 'a4958b4d',
  wrDailies: '7748b9b2', wrDailiesWorld: '149a72ad', wrAdvantage: 'd5bd28f0',
  // dailies v2 (DailiesTerms += maze spec, ghost kind, ghost tier multiple;
  // 2026-09-29 += targetMultBps, lbShareBps, lbTopN -> new tuple selectors)
  wrRegisterFull: '9ad48fcb', wrRegisterOpenFull: '68d626ac',
  // entries carry no dailies of their own (owner ruling 2026-10-03): plain registerEntryWorld
  wrRegisterEntry: 'ca33f79b', wrFamilyTracks: '41d633e1',
  // CommunityCampaign
  ccBudInfo: 'ee987db1', ccBudDetail: '5818455b', ccBudFromPet: 'd382f0c3', ccBudFromBud: '80b25727',
  ccBudFromCampaignBud: '88a089bd', ccDelete: '80012326', ccTrain: 'e540548b', ccTrial: '72b6c4e3',
  ccCommitGhost: '70d4e704', ccSettleGhost: '3e221cee', ccWorldTrainingRaces: 'ba5fc7ce',
  // the probe-gated curriculum on community / entry worlds (owner ruling 2026-10-03 B)
  ccArm: 'd02228dc', ccProbe: '43bd1609', ccCurriculumOf: '4d7606a2', ccProbePoolOf: '9bd0d15c', ccRungState: '345636b0',
  // FamilyTracks (the built-in track families as public draws + probe pools)
  ftDraw: 'c1f80ec9', ftBuildPool: '7d168128', ftPoolOf: '33f68b73', ftDrawIdOf: '0e8622df', ftDrawOf: '82f4eab1',
  // CommunityLoops
  clInfo: '5aecf80c', clFund: '2db75d40', clClaimDaily: '0fa4de56', clClaimOwner: '414dcfdb',
  clDailyClaimed: '345f700d', clDayBudget: 'ee15804b', clDayOpened: '05faf844', clToday: 'b74e452b',
  clGhostClaimed: 'f724d6b2', clDailyPaid: '331bfbcc', clSnapshot: '725e93b2',
  // challenge daily + creator options (2026-09-29, research/inverted-ghost.md §9.2)
  clChallenge: '345afc6e', clLbClaim: '9371ec55', clLbSweep: 'b01ba9f2', clLbOf: 'dddf964d', clLbShare: '164bcf85',
  clLbClaimed: '752be16c', clTarget: '90e6a7e3',
  // Workshop
  wsPublisherOf: 'b3835ba0',
  // ERC-20 (CDT / BYTES)
  ercBalanceOf: '70a08231', ercAllowance: 'dd62ed3e', ercApprove: '095ea7b3', cdtMint: '40c10f19',
};
const XTOPIC = {
  ccBudded: '0xd8338aa35c769316c0679e2a70071dd21d978674a63fdc3fa710eed3face6ced',   // Budded(address,uint32,uint8,uint256,uint256,bool,bool)
  ccTrial: '0x5078e59b17c7cdd1e20bfa790e59af21c9ef36129bfb58dee06d089aee2938c8',
  clDailyRun: '0x56954f98955735182a6a9b3efa5d6e497896ba8401ab94122f8bff2e92261ba1', // DailyRun(address,uint32,uint8,uint32,uint256,bool,uint256)
  clDailyTimed: '0x55bdc7295087450f4d5079e8d4248e14adfee5697a043f1149c00200dd97f6e5', // DailyTimed(address,uint32,uint32,uint16,uint16)
  wrRegistered: '0x2af5b774c2187f5712823e364c6194511cc9d04d63d3d408462985b42ff86bc7',
  ghostTrial: '0x8efa75050650c4ae213ce97f86b6515ec8754c42d9ef8ed1553104a4f46c15f8',
  ghostTrialRearmed: '0x3d6087b61e3b1a8f170404845c30b148d13b1bac5ffce9acd6d8ad1440b5761a',
};
// DailyMazeSpec (src/DailyMazeSpec.sol) and WorldRegistry.DailiesTerms (dailies v2)
const DMSPEC_T = 'tuple(uint8,uint8,uint8,uint8,bool,uint8,uint8,uint8,uint8,uint8,uint8,uint8,uint8,uint16)';
const DAILIES_T = `tuple(bool,uint8,uint256,uint16,uint16,uint256,uint16,${DMSPEC_T},uint8,uint16,uint16,uint16,uint8)`;
const LB_CLAIM_DAYS = 7; // CommunityLoops.LB_CLAIM_DAYS
const WR = () => RPC.addr.worldRegistry;
const CC = () => RPC.addr.communityCampaign;
const CL = () => RPC.addr.communityLoops;
const IG = () => RPC.addr.invertedGhost;
const ASSETS = [
  { key: 'CDT', addr: () => RPC.addr.cdt, dec: 18n, icon: '🔷' },
  { key: 'BYTES', addr: () => RPC.addr.token, dec: 0n, icon: '🪙' },
];
function fmtAsset(asset, v) {
  const a = ASSETS[asset] || ASSETS[0], n = BigInt(v || 0);
  if (a.dec === 0n) return `${n} ${a.key}`;
  const one = 10n ** a.dec, whole = n / one, frac = (n % one).toString().padStart(Number(a.dec), '0').slice(0, 2);
  return `${whole}.${frac} ${a.key}`;
}
const toUnits = (asset, x) => { const a = ASSETS[asset] || ASSETS[0]; const [w, f = ''] = String(x || '0').split('.'); return BigInt(w || 0) * 10n ** a.dec + (a.dec ? BigInt((f + '0'.repeat(Number(a.dec))).slice(0, Number(a.dec)) || 0) : 0n); };
async function ercBal(asset, who) { try { return (await RPC.call(ASSETS[asset].addr(), XSEL.ercBalanceOf, ['address'], [who || RPC.from], ['uint256big']))[0]; } catch (e) { return 0n; } }
async function ercAllow(asset, spender) { try { return (await RPC.call(ASSETS[asset].addr(), XSEL.ercAllowance, ['address', 'address'], [RPC.from, spender], ['uint256big']))[0]; } catch (e) { return 0n; } }
/// approve-then-call for a CDT/BYTES pull (bud fees, pot funding, IG fees).
async function payAsset(asset, spender, amount, label, doCall) {
  const amt = BigInt(amount || 0);
  if (amt > 0n) {
    const bal = await ercBal(asset);
    if (bal < amt) { toast(`${label} needs ${fmtAsset(asset, amt)}; you have ${fmtAsset(asset, bal)}.`, 3600); throw new Error('insufficient ' + ASSETS[asset].key); }
    if ((await ercAllow(asset, spender)) < amt) {
      toast(`🔏 Step 1/2: approving ${fmtAsset(asset, amt)} for ${label}…`, 1800);
      await RPC.send(ASSETS[asset].addr(), XSEL.ercApprove, ['address', 'uint256'], [spender, amt.toString()]);
    }
  }
  return doCall();
}
function dailiesObj(t) {
  return { enabled: t[0], feeAsset: t[1], budFee: t[2], ownerFeeBps: t[3], claimBps: t[4], claimCap: t[5], budgetBps: t[6],
    maze: mazeSpecObj(t[7] || []), ghostKind: Number(t[8] || 0), ghostMultBps: Number(t[9] || 0),
    targetMultBps: Number(t[10] || 0), lbShareBps: Number(t[11] || 0), lbTopN: Number(t[12] || 0) };
}
/// Today's leaderboard + yesterday's claimable place (CommunityLoops leaderboard add-on).
async function loadLeaderboard(w, today) {
  const rd = (day) => rcall(CL(), XSEL.clLbOf, ['uint32', 'uint32'], [w.id, day], ['uint256big', 'uint256big', 'bool', 'uint32[]', 'uint16[]'])
    .then(r => ({ day, reserve: r[0], claimed: r[1], swept: r[2], keys: r[3].map(Number), counts: r[4].map(Number) })).catch(() => null);
  w.lb = await rd(today);
  const y = await rd(today - 1);
  if (y) {
    y.share = await call1(CL(), XSEL.clLbShare, ['uint32', 'uint32', 'address'], [w.id, today - 1, RPC.from], 'uint256big').catch(() => 0n);
    y.claimedMe = await call1(CL(), XSEL.clLbClaimed, ['uint32', 'uint32', 'address'], [today - 1, w.dw, RPC.from], 'bool').catch(() => false);
  }
  w.lbPrev = y;
}

async function loadCommunity() {
  if (!WR()) return null;
  const me = RPC.from;
  const n = await call1(WR(), XSEL.wrCount, [], [], 'uint32');
  const today = CL() ? await call1(CL(), XSEL.clToday, [], [], 'uint32').catch(() => 0) : 0;
  const worlds = await Promise.all(Array.from({ length: n }, (_, i) => i + 1).map(async (id) => {
    const sp = await rcall(WR(), XSEL.wrSpec, ['uint32'], [id], ['address', 'uint256[]', 'uint256', 'uint32', 'uint16', 'uint16', 'uint64', 'string']);
    const [open, parent] = await rcall(WR(), XSEL.wrKind, ['uint32'], [id], ['bool', 'uint32']);
    const [hasMode, modeT] = await rcall(WR(), XSEL.wrMode, ['uint32'], [id], ['bool', MODE_T]);
    const rules = await call1(WR(), XSEL.wrRules, ['uint32'], [id], 'uint16').catch(() => 1);
    const adv = await rcall(WR(), XSEL.wrAdvantage, ['uint32'], [id], ['bool', 'uint64', 'uint64']).catch(() => [false, 0, 0]);
    const w = { id, creator: sp[0], rungs: sp[1].map(Number), trial: Number(sp[2]), bar: sp[3], dnf: sp[4], maxTicks: sp[5], registeredAt: Number(sp[6]),
      name: sp[7], open, parent, hasMode, mode: modeOf(modeT), rules, warn: adv[0] };
    if (CL()) {
      try {
        const di = await rcall(CL(), XSEL.clInfo, ['uint32'], [id], ['uint32', DAILIES_T, 'uint256big', 'uint256big', 'uint256big']);
        w.dw = di[0]; w.dailies = dailiesObj(di[1]); w.pot = di[2]; w.owed = di[3]; w.earned = di[4];
        const opened = await call1(CL(), XSEL.clDayOpened, ['uint32', 'uint32'], [today, w.dw], 'bool').catch(() => false);
        w.budgetLeft = opened ? await call1(CL(), XSEL.clDayBudget, ['uint32', 'uint32'], [today, w.dw], 'uint256big').catch(() => 0n)
          : (w.pot * BigInt(w.dailies.budgetBps || 0) / 10000n);
        w.claimedToday = await call1(CL(), XSEL.clDailyClaimed, ['uint32', 'uint32', 'address'], [today, w.dw, me], 'bool').catch(() => false);
        if (w.dailies.enabled) {
          w.dailyGhost = await call1(CL(), DSEL.dailyGhostOf, ['uint32'], [id], 'uint256big').catch(() => 0n);
          w.ghostClaimedToday = await call1(CL(), XSEL.clGhostClaimed, ['uint32', 'uint32', 'address'], [today, w.dw, me], 'bool').catch(() => false);
          w.paidToday = await call1(CL(), XSEL.clDailyPaid, ['uint32', 'uint32', 'address'], [today, w.dw, me], 'uint256big').catch(() => 0n);
          if (w.dailies.targetMultBps) w.target = await call1(CL(), XSEL.clTarget, ['uint32', 'uint32'], [id, today], 'uint16').catch(() => 0);
          if (w.dailies.lbTopN) await loadLeaderboard(w, today);
        }
      } catch (e) { w.dailies = null; }
    }
    if (!open && CC()) {
      // the probe gate (CommunityCampaign.curriculumOf; all zero == ungated)
      try {
        const cu = await rcall(CC(), XSEL.ccCurriculumOf, ['uint32'], [id], [GATE_T, 'uint16[]', 'uint64']);
        const g = cu[0].map(Number);
        if (g[0] > 0) { w.gate = { probeRaces: g[0], reviewRaces: g[1], probeEps: g[2], rehearse: g[3], probeMult: g[4], alphaAfter: g[5] }; w.rungFams = cu[1].map(Number); w.selfMask = Number(cu[2]); }
      } catch (e) {}
      w.buds = await Promise.all(Array.from({ length: 9 }, (_, s) =>
        rcall(CC(), XSEL.ccBudInfo, ['address', 'uint32', 'uint8'], [me, id, s], ['bool', 'bool', 'uint32', 'uint32', 'uint256'])
          .then(r => ({ slot: s, exists: r[0], certified: r[1], races: r[2], trials: r[3], carId: r[4] }))));
      for (const b of w.buds) if (b.exists) {
        const dd = await rcall(CC(), XSEL.ccBudDetail, ['address', 'uint32', 'uint8'], [me, id, b.slot], ['bool', 'bool', 'uint64', 'uint256', 'uint32']);
        Object.assign(b, { pending: dd[0], fromPet: dd[1], targetBlock: Number(dd[2]), parent: dd[3], gen: dd[4] });
        if (w.gate) {
          const rs = await rcall(CC(), XSEL.ccRungState, ['address', 'uint32', 'uint8'], [me, id, b.slot], ['uint64', 'uint64', 'uint32', 'uint16', 'uint8', 'bool']).catch(() => null);
          if (rs) Object.assign(b, { graduated: Number(rs[0]), trainable: Number(rs[1]), probes: Number(rs[2]), sinceProbe: Number(rs[3]), lastRung: Number(rs[4]), trialOpen: !!rs[5] });
        }
        CAMP.budNames.set(BigInt(b.carId).toString(), `C${id}·S${b.slot + 1}`);
      }
      // family-draw rungs (FamilyTracks.drawOf) get their family's name
      if (FT()) w.rungLabels = await Promise.all(w.rungs.map(t => rcall(FT(), XSEL.ftDrawOf, ['uint256'], [t], ['bool', 'uint8', 'uint8', 'uint32'])
        .then(r => (r[0] ? `🧬 ${famName(Number(r[1]), Number(r[2]))} #${Number(r[3])}` : null)).catch(() => null)));
    } else w.buds = [];
    return w;
  }));
  // my Workshop tracks (the only tracks I may build worlds from)
  let tracks = [];
  try {
    const [cnt] = await RPC.call(WORKSHOP(), SEL.wsCount, [], [], ['uint']);
    if (cnt) {
      const r = await RPC.call(WORKSHOP(), SEL.wsPage, ['uint256', 'uint256'], [0, Math.min(cnt, 200)],
        ['address[]', 'uint256[]', 'uint256[]', 'uint32[]', 'uint32[]', 'uint32[]', 'uint16[]', 'uint16[]', 'uint32[]', 'uint32[]', 'uint256[]']);
      tracks = r[0].map((a, i) => ({ author: a, trackId: Number(r[1][i]), name: decodeName(r[2][i]), par: r[7][i], idx: i, createdAt: r[9][i] }))
        .filter(t => isMe(t.author));
    }
  } catch (e) {}
  CAMP.comm = { worlds, today, tracks };
  if (!CAMP.data && WC()) { try { await loadCampaign(); } catch (e) {} }
  return CAMP.comm;
}
/// Who pulls the bud fee (mirrors CommunityCampaign._bud -> InvertedGhost.onBud
/// -> CommunityLoops.onBud). Entries are track cohorts for beating the IG
/// (owner ruling 2026-10-03): EVERY entry bud pays the overarching IG world —
/// LIVE: the IG fee (winner pot + poster share); WON: the IG world's challenge
/// daily bud fee (w.dailies of an entry ARE the open world's terms), or only
/// the poster's owner share if the poster chose no dailies. A normal world:
/// its own dailies bud fee, else free.
function commBudFee(w) {
  const ig = w.parent && CAMP.ig && CAMP.ig[w.parent];
  if (ig && ig.posted && ig.live) {
    return ig.feeAmount > 0n ? { asset: ig.feeAsset, amount: ig.feeAmount, spender: IG(), why: `the Inverted Ghost's fee (${(ig.ownerFeeBps / 100).toFixed(0)}% to the poster, the rest to the winner pot)` } : null;
  }
  if (w.dailies && w.dailies.enabled) {
    return w.dailies.budFee > 0n ? { asset: w.dailies.feeAsset, amount: w.dailies.budFee, spender: CL(), why: `${w.parent ? "the IG world's challenge-daily pot" : 'the dailies pot'} (${(w.dailies.ownerFeeBps / 100).toFixed(0)}% owner share)` } : null;
  }
  if (ig && ig.posted && !ig.live) {
    const share = ig.feeAmount * BigInt(ig.ownerFeeBps) / 10000n;
    return share > 0n ? { asset: ig.feeAsset, amount: share, spender: IG(), why: "the poster's owner share of the IG fee (the IG is won and has no challenge daily)" } : null;
  }
  return null;
}
function kindLabel(w, all) {
  if (w.open) return `<span class="chipTag vio" title="Open curriculum: the creator posted only the trial side. Players compete by submitting curricula (entry worlds).">👻 open curriculum</span>`;
  if (w.parent) {
    const p = all.find(x => x.id === w.parent);
    return `<span class="chipTag cy" title="An entry world: a curriculum submitted against open world #${w.parent}; it inherits that world's trial.">entry → #${w.parent}</span>
      <span class="rec" style="font-size:11.5px">curriculum by <b>${isMe(w.creator) ? 'you' : shortAddr(w.creator)}</b> vs <b>${p ? (isMe(p.creator) ? 'your' : shortAddr(p.creator) + "'s") : '?'}</b> ghost</span>`;
  }
  return `<span class="chipTag">normal</span>`;
}
function dailiesLine(w) {
  if (!w.dailies || !w.dailies.enabled) return `<span class="rec" style="color:var(--ink-dim)">no dailies</span>`;
  const d = w.dailies;
  if (w.parent) return `🏆 the IG world #${w.parent}'s <b>challenge daily</b> (entries have none of their own) · pot <b style="color:var(--mint)">${fmtAsset(d.feeAsset, w.pot)}</b> · post-win bud fee ${fmtAsset(d.feeAsset, d.budFee)}`;
  return `📅 dailies in <b>${ASSETS[d.feeAsset].key}</b> · bud fee <b>${fmtAsset(d.feeAsset, d.budFee)}</b>${w.open ? ' (after the win)' : ''} · owner ${(d.ownerFeeBps / 100).toFixed(1)}% ·
    pot <b style="color:var(--mint)">${fmtAsset(d.feeAsset, w.pot)}</b> · today's budget ${fmtAsset(d.feeAsset, w.budgetLeft)} ·
    per claim ${(d.claimBps / 100).toFixed(2)}% of pot${d.claimCap > 0n ? ` (cap ${fmtAsset(d.feeAsset, d.claimCap)})` : ''}
    · ${d.maze && d.maze.w ? `🌀 ${d.maze.w}×${d.maze.h} daily maze` : 'rung daily'}${d.ghostKind ? ` · 👻 ghost tier ×${(d.ghostMultBps / 10000).toFixed(2)}` : ''}${optionsLine(d)}${w.open ? ' · 🏆 <b>challenge daily</b> (race it with a bud from any entry)' : ''}`;
}
/// The creator options (2026-09-29): time target + leaderboard add-on.
function optionsLine(d) {
  return `${d.targetMultBps ? ` · ⏱ within ×${(d.targetMultBps / 10000).toFixed(2)} of the day's best time` : ''}${d.lbTopN ? ` · 🏅 top ${d.lbTopN} share ${(d.lbShareBps / 100).toFixed(0)}% of the day's budget` : ''}`;
}

async function renderCommunityView(body) {
  if (!WR() || !CC()) { body.innerHTML = `<div class="card" style="padding:16px"><div class="rec">Community worlds aren't wired on this deployment.</div></div>`; return; }
  body.innerHTML = `<div class="card" style="padding:16px"><div class="rec" style="color:var(--ink-dim)">🌐 Reading the world registry…</div></div>`;
  if (typeof loadIG === 'function') await loadIG().catch(() => {});
  const c = await loadCommunity();
  if (!CAMP.csel || !c.worlds.find(w => w.id === CAMP.csel)) CAMP.csel = (c.worlds.find(w => !w.open) || c.worlds[0] || {}).id || null;
  const cards = c.worlds.map(w => {
    const mine = w.buds.filter(b => b.exists).length, certs = w.buds.filter(b => b.exists && b.certified).length;
    return `<div class="card wCard ${w.id === CAMP.csel ? 'sel' : ''}" data-cworld="${w.id}">
      <div class="medal" style="background:radial-gradient(circle at 35% 30%, ${w.open ? '#b48bff' : w.parent ? '#59d5ff' : '#4ef0b2'}, #14224d)">${w.open ? '👻' : w.parent ? '📜' : '🪐'}</div>
      <div style="min-width:0"><h3>#${w.id} · ${esc(w.name || 'Untitled world')} ${modeBadge(w.mode)} <span class="chipTag">rules v${w.rules}</span> ${kindLabel(w, c.worlds)}
        ${w.warn ? `<span class="chipTag warn" title="Creator-advantage disclosure: the trial track was published on an EARLIER day than this registration, so the creator had time to pre-train on it.">⚠ creator had a head start</span>` : ''}</h3>
        <div class="sub">by <b>${isMe(w.creator) ? 'you' : shortAddr(w.creator)}</b> · ${w.open ? 'trial only' : `${w.rungs.length} rungs`} · ${trialLine(w)}<br>${dailiesLine(w)}</div></div>
      <div style="display:grid;gap:6px;justify-items:end">${w.open ? '' : trialGauge(w, bestOf(w, []))}
        <span class="rec" style="font-size:11.5px;color:var(--ink-dim)">${w.open ? 'play via entries' : `${mine}/9 buds${certs ? ` · ⭐ ${certs}` : ''}`}</span></div></div>`;
  }).join('');
  body.innerHTML = `
    <div class="sub" style="border-left:3px solid var(--cyan);padding-left:10px;margin-bottom:10px;font-size:13px;color:var(--ink-dim);line-height:1.5">
      🌐 <b style="color:var(--ink)">Community worlds.</b> Anyone can register a world: rungs from <b>their own Workshop tracks</b> or the <b>built-in track families</b> (public draws), plus a trial track of their own; the creator can arm the <b>🎓 probe-gated curriculum</b> (the campaign's anti-overtraining rules).
      Budding into community worlds is free unless the creator set a <b>dailies bud fee</b>; that fee (minus the creator's owner share) funds a
      <b>daily pot</b> that anyone can top up and finishers claim from. Nothing is ever minted.</div>
    <div class="modalBtns" style="justify-content:flex-start;margin:0 0 12px"><button class="btn mint small" id="cwRegister">＋ Register a world from your tracks</button>
      <span class="rec" style="align-self:center;font-size:12px;color:var(--ink-dim)">${c.tracks.length} published ${c.tracks.length === 1 ? 'track' : 'tracks'} of yours (BUILD tab publishes more)</span></div>
    ${c.worlds.length ? `<div class="wGrid">${cards}</div>` : `<div class="card" style="padding:16px"><div class="rec">No community worlds yet. Be the first.</div></div>`}
    <div id="cwDetail"></div>`;
  $('cwRegister').onclick = () => openRegisterWorld();
  body.querySelectorAll('[data-cworld]').forEach(el2 => el2.onclick = () => { SND.click(); CAMP.csel = Number(el2.dataset.cworld); CAMP.cslot = null; renderCommunityView(body); });
  renderCommunityDetail();
}

function renderCommunityDetail() {
  const host = $('cwDetail'); if (!host || !CAMP.comm) return;
  const w = CAMP.comm.worlds.find(x => x.id === CAMP.csel); if (!w) { host.innerHTML = ''; return; }
  const me = isMe(w.creator);
  const fee = commBudFee(w);
  const parts = [];
  parts.push(`<h3>🪐 #${w.id} · ${esc(w.name || 'Untitled')} ${modeBadge(w.mode)} <span class="chipTag">rules v${w.rules}</span></h3>
    <div class="sub" style="margin-top:4px">${trialLine(w)} on track #${w.trial}. Created by <b>${me ? 'you' : shortAddr(w.creator)}</b>${w.registeredAt ? ` on ${new Date(w.registeredAt * 1000).toUTCString().slice(5, 16)}` : ''}.</div>`);
  // dailies + pot + owner fee
  if (w.dailies && w.dailies.enabled) {
    const d = w.dailies;
    parts.push(`<div class="card" style="padding:12px 14px;margin-top:12px;background:var(--card2)">
      <b>📅 ${w.open || w.parent ? 'Challenge daily pot' : 'Daily pot'}</b> <span class="rec" style="font-size:12px;color:var(--ink-dim)">· ${ASSETS[d.feeAsset].key}${w.parent ? ` · the IG world #${w.parent}'s daily: entries have no dailies of their own` : w.open ? ' · shared by every entry of this challenge · funded by deposits and, once the ghost is beaten, every entry bud\'s fee' : ''}</span>
      <div class="kv" style="margin-top:8px">
        <div class="stat"><span class="k">Pot</span><span class="v" style="color:var(--mint)">${fmtAsset(d.feeAsset, w.pot)}</span></div>
        <div class="stat"><span class="k">Today's budget</span><span class="v">${fmtAsset(d.feeAsset, w.budgetLeft)}</span></div>
        <div class="stat"><span class="k">Per claim</span><span class="v">${(d.claimBps / 100).toFixed(2)}%${d.claimCap > 0n ? ` ≤ ${fmtAsset(d.feeAsset, d.claimCap)}` : ''}</span></div>
        ${w.open || w.parent ? `<div class="stat"><span class="k">Claim with</span><span class="v">any entry</span></div>` : `<div class="stat"><span class="k">Owner share</span><span class="v">${(d.ownerFeeBps / 100).toFixed(1)}%</span></div>`}
      </div>
      <div style="display:flex;gap:6px;flex-wrap:wrap;align-items:center;margin-top:10px">
        <input class="fld" id="cwFundAmt" style="width:110px" value="${d.feeAsset === 1 ? '20' : '5'}"> ${ASSETS[d.feeAsset].key}
        <button class="btn cyan small" id="cwFund" title="CommunityLoops.fund: permissionless deposit into the pot">Fund the pot</button>
        ${me && !w.parent ? `<span style="margin-left:auto" class="rec">owner fees owed <b>${fmtAsset(d.feeAsset, w.owed)}</b> (lifetime ${fmtAsset(d.feeAsset, w.earned)})</span>
          <button class="btn amber small" id="cwClaimOwner" ${w.owed > 0n ? '' : 'disabled'}>Claim owner fee</button>` : ''}
      </div></div>
      <div id="cwDailyCard"></div>`);
  }
  if (w.open) {
    parts.push(`<div class="sub" style="margin-top:12px">This is an <b>open-curriculum</b> world (Inverted Ghost toggle): it has only a trial. Play it through its entry worlds, or open the 👻 Inverted Ghost view to post / enter the challenge.${w.dailies && w.dailies.enabled ? ' Its <b>challenge daily</b> above is THE daily of every entry: raced with a bud from <b>any</b> of its entries, once per wallet per day.' : ''}</div>
      ${CAMP.clast && CAMP.clast.world === w.id ? `<div class="rewardLine" style="margin-top:10px"><span>${CAMP.clast.text}</span>${CAMP.clast.replay ? '<button class="btn ghost small" id="cwWatch">▶ Watch</button>' : ''}</div>` : ''}`);
    host.innerHTML = `<div class="card wDetail">${parts.join('')}</div>`;
    bindCommDaily(w);
    if ($('cwWatch')) $('cwWatch').onclick = () => commReplay(w, CAMP.clast);
    return;
  }
  const slots = w.buds.map(b => {
    if (!b.exists) return `<div class="slot empty"><span style="font-size:11px;letter-spacing:1px;font-weight:800">SLOT ${b.slot + 1}</span>
      <button class="btn ghost small" data-cbud="${b.slot}">＋ Bud here</button><span style="font-size:10.5px">${fee ? fmtAsset(fee.asset, fee.amount) : 'free'}</span></div>`;
    return `<div class="slot ${b.certified ? 'cert' : ''} ${CAMP.cslot === b.slot ? 'selSlot' : ''}" data-cslot="${b.slot}">
      <div class="sHd"><b>S${b.slot + 1}</b>${b.certified ? '<span class="chipTag warn">⭐ certified</span>' : b.pending ? '<span class="chipTag cy">👻 ghost trial pending</span>' : '<span class="chipTag">youth</span>'}</div>
      <div class="sStat">from ${parentLabel2(b.parent)}${b.fromPet ? ' · <span title="Rooted directly from a pet: a fresh lineage (the only kind an IG scores)">fresh line</span>' : ''}</div>
      <div class="sStat"><b>${b.races}</b> races · <b>${b.trials}</b> trials · gen ${b.gen}</div>
      ${w.gate ? `<div class="sStat rungRow">${w.rungs.map((_, i) => { const st = rungStatus(b, i);
        return `<span class="chipTag ${st === 'grad' ? 'ok' : st === 'lock' ? '' : 'cy'}" title="R${i + 1}: ${st === 'grad' ? 'graduated (passed its probe), locked against training' : st === 'lock' ? 'locked: graduate the earlier rungs first' : 'open: train here, then run its probe'}">${st === 'grad' ? '🎓' : st === 'lock' ? '🔒' : '▶'} R${i + 1}</span>`; }).join(' ')}</div>` : ''}
      ${w.gate && !b.certified && probeDue(w, b) ? `<div class="sStat probeDue" style="color:var(--violet)"><b>🔬 Probe due</b>: ${PROBE_DUE} races since this rung's last probe (the stop rule)</div>` : ''}
      ${w.gate && !b.certified && !b.pending && allGraduated(w, b) ? `<div class="sStat trialPrompt" style="color:var(--amber)"><b>🎓 All rungs graduated: ${w.parent ? 'take on the ghost!' : 'try the Trial!'}</b></div>` : ''}
      <div class="sBtns">${b.certified ? '' : b.pending ? `<button class="btn amber" data-csettle="${b.slot}">Settle ghost trial</button>` : `
        ${w.gate && allGraduated(w, b) ? '' : `<button class="btn cyan" data-ctrain="${b.slot}">🧠 Train</button>`}
        ${w.gate && !allGraduated(w, b) ? `<button class="btn violet" data-cprobe="${b.slot}" title="Run the rung's PROBE: eval-only races on ${w.selfMask & (1 << commRung(w, b)) ? 'held-out race seeds of the rung track' : 'fresh draws of the rung\'s family (never trained)'}, plus review races on the graduated rungs. Passing graduates the rung. Free beyond gas; never trains.">🔬 Probe</button>` : ''}
        <button class="btn amber ${w.gate && !allGraduated(w, b) ? 'lockedBtn' : w.gate ? 'pulse' : ''}" data-ctrial="${b.slot}" title="${w.gate && !allGraduated(w, b) ? 'LOCKED until every rung graduated (the probe-gated curriculum)' : w.parent ? 'The ghost trial (commit, then settle on a future block)' : 'The free Trial'}">${w.gate && !allGraduated(w, b) ? '🔒' : '👻'} ${w.parent ? 'Ghost trial' : 'Trial'}</button>`}
        ${w.dailies && w.dailies.enabled ? `<button class="btn ghost" data-cdaily="${b.slot}" title="CommunityLoops.claimDaily">📅</button>` : ''}
        ${b.pending ? '' : `<button class="btn ghost" data-cdel="${b.slot}" title="Free the slot">🗑</button>`}</div></div>`;
  }).join('');
  const rung = CAMP.crung && CAMP.crung[w.id] || 0;
  const selB = CAMP.cslot !== null && CAMP.cslot !== undefined ? w.buds[CAMP.cslot] : null;
  parts.push(`<div class="sectionTitle" style="margin:14px 0 6px">Rungs</div>
    ${w.gate ? `<div class="rec gateNote" style="font-size:12px;color:var(--ink-dim);margin-bottom:6px">🎓 <b style="color:var(--ink)">Probe-gated curriculum</b> (the campaign's rules, set by the creator): train a rung, then run its <b>🔬 probe</b>: ${w.gate.probeRaces} eval-only races on ${w.selfMask ? 'fresh family draws (or held-out race seeds for a fixed rung)' : 'fresh draws from the rung\'s family (tracks it never trained on)'}, each within ${(w.gate.probeMult / 10000).toFixed(1)}× the draw's best time, plus ${w.gate.reviewRaces} review races on the rungs it already graduated. Passing <b>graduates</b> the rung: it locks (no overtraining) and the next rung opens. Later rungs <b>rehearse</b> graduated ones 1 race in ${w.gate.rehearse} at half the NN alpha; a rung trains at most <b>${PROBE_DUE} races between probes</b>, and the ${w.parent ? 'ghost trial' : 'Trial'} is <b>locked</b> until every rung graduated.</div>` : ''}
    <div class="rungRow">${w.rungs.map((t, i) => { const st = w.gate && selB ? rungStatus(selB, i) : '';
      return `<button class="rung ${i === rung ? 'on' : ''} ${st}" data-crung="${i}" title="Track #${t}${w.rungLabels && w.rungLabels[i] ? ' · ' + w.rungLabels[i] : ''}${st === 'grad' ? ' · graduated (locked)' : st === 'lock' ? ' · locked until the earlier rungs graduate' : ''}">${st === 'grad' ? '🎓 ' : st === 'lock' ? '🔒 ' : ''}R${i + 1}${w.rungLabels && w.rungLabels[i] ? ' 🧬' : ''}</button>`; }).join('')}
      <button class="rung" data-peek="${w.rungs[rung]}">👁 R${rung + 1}</button>
      <button class="rung" data-peek="${w.trial}">👻 trial track</button></div>
    ${w.rungLabels && w.rungLabels.some(Boolean) ? `<div class="rec" style="font-size:11.5px;color:var(--ink-dim);margin-top:4px">${w.rungs.map((t, i) => `R${i + 1}: ${w.rungLabels[i] || `🛠 Workshop #${t}`}`).join(' · ')}</div>` : ''}
    <div class="sectionTitle" style="margin:14px 0 8px">Your 9 slots <span style="font-weight:600;letter-spacing:0;text-transform:none">· bud fee: ${fee ? `<b>${fmtAsset(fee.asset, fee.amount)}</b> to ${fee.why}` : '<b>free</b> (community budding has no faucet to protect)'}</span></div>
    <div class="slotGrid">${slots}</div>
    ${CAMP.clast ? `<div class="rewardLine" style="margin-top:10px"><span>${CAMP.clast.text}</span>${CAMP.clast.replay ? '<button class="btn ghost small" id="cwWatch">▶ Watch</button>' : ''}</div>` : ''}`);
  host.innerHTML = `<div class="card wDetail">${parts.join('')}</div>`;
  bindCommDaily(w);
  host.querySelectorAll('[data-peek]').forEach(b => b.onclick = () => peekTrack(Number(b.dataset.peek)));
  host.querySelectorAll('[data-crung]').forEach(b => b.onclick = () => { CAMP.crung = CAMP.crung || {}; CAMP.crung[w.id] = Number(b.dataset.crung); renderCommunityDetail(); });
  host.querySelectorAll('[data-cbud]').forEach(b => b.onclick = () => openCommBudModal(w, Number(b.dataset.cbud)));
  host.querySelectorAll('[data-ctrain]').forEach(b => b.onclick = () => commTrain(w, Number(b.dataset.ctrain), b));
  host.querySelectorAll('[data-cprobe]').forEach(b => b.onclick = () => commProbe(w, Number(b.dataset.cprobe), b));
  host.querySelectorAll('[data-cslot]').forEach(el2 => el2.addEventListener('click', (ev) => { if (ev.target.closest('button')) return; CAMP.cslot = Number(el2.dataset.cslot); renderCommunityDetail(); }));
  host.querySelectorAll('[data-ctrial]').forEach(b => b.onclick = () => {
    const sb = w.buds[Number(b.dataset.ctrial)];
    if (w.gate && !allGraduated(w, sb)) { toast(`🔒 Locked: graduate every rung first (${w.rungs.map((_, i) => ((sb.graduated >> i) & 1) ? '' : `R${i + 1}`).filter(Boolean).join(', ')} to go).`, 2800); return; }
    return w.parent ? commGhostTrial(w, Number(b.dataset.ctrial), b) : commTrial(w, Number(b.dataset.ctrial), b);
  });
  host.querySelectorAll('[data-csettle]').forEach(b => b.onclick = () => commSettleGhost(w, Number(b.dataset.csettle), b));
  host.querySelectorAll('[data-cdaily]').forEach(b => b.onclick = () => commDaily(w, Number(b.dataset.cdaily), b));
  host.querySelectorAll('[data-cdel]').forEach(b => b.onclick = async () => {
    try { await sendTx('deleteBud', XSEL.ccDelete, ['uint32', 'uint8'], [w.id, Number(b.dataset.cdel)], CC()); await renderCommunityView($('worldsBody')); } catch (e) {}
  });
  if ($('cwWatch')) $('cwWatch').onclick = () => commReplay(w, CAMP.clast);
}
function bindCommDaily(w) {
  if ($('cwDailyCard') && w.dailies && w.dailies.enabled) renderCommDailyCard(w);
  if ($('cwFund')) $('cwFund').onclick = async () => {
    const d = w.dailies, amt = toUnits(d.feeAsset, $('cwFundAmt').value);
    if (amt <= 0n) return;
    $('cwFund').disabled = true;
    try {
      await payAsset(d.feeAsset, CL(), amt, 'funding the pot', () => sendTx('fund', XSEL.clFund, ['uint32', 'uint256'], [w.id, amt.toString()], CL()));
      SND.chime(); toast(`📅 Pot funded with ${fmtAsset(d.feeAsset, amt)}.`);
      await refreshPet().catch(() => {}); renderPetPanel();
      await renderCommunityView($('worldsBody'));
    } catch (e) { $('cwFund').disabled = false; }
  };
  if ($('cwClaimOwner')) $('cwClaimOwner').onclick = async () => {
    try { await sendTx('claimOwnerFee', XSEL.clClaimOwner, ['uint32'], [w.id], CL()); SND.fanfare(); toast('💰 Owner fee claimed.'); await refreshPet().catch(() => {}); renderPetPanel(); await renderCommunityView($('worldsBody')); } catch (e) {}
  };
}
async function openCommBudModal(w, slot) {
  const d = CAMP.data || { pets: [], petNames: {} };
  const fee = commBudFee(w);
  const ccCerts = CAMP.comm.worlds.flatMap(x => x.buds.filter(b => b.exists && b.certified).map(b => ({ kind: 'cc', world: x.id, slot: b.slot, label: `C${x.id}·S${b.slot + 1}` })));
  const wcCerts = (CAMP.data ? CAMP.data.worlds : []).flatMap(x => x.buds.filter(b => b.exists && b.certified).map(b => ({ kind: 'wc', world: x.id, slot: b.slot, label: slotName(x.id, b.slot) })));
  const opts = d.pets.map(id => ({ kind: 'pet', id, label: `🐾 ${d.petNames[id] || 'Pet #' + id}` })).concat(ccCerts.map(x => Object.assign(x, { label: '⭐ ' + x.label + ' (community)' })), wcCerts.map(x => Object.assign(x, { label: '⭐ ' + x.label + ' (campaign)' })));
  showModal(`<h2>🌱 Bud into #${w.id} · ${esc(w.name)}</h2>
    <div class="sub">Any pet can root a bud here (a <b>fresh lineage</b>), or branch from any of your ⭐ certified buds (community or campaign).</div>
    <div class="formGrid"><label class="full">Parent<select id="cbSrc">${opts.map((o, i) => `<option value="${i}">${esc(o.label)}</option>`).join('')}</select></label></div>
    ${fee ? `<div class="rewardLine" style="margin-top:10px"><span>Bud fee → ${fee.why}</span><b>${fmtAsset(fee.asset, fee.amount)}</b></div>
      <div class="rec" id="cbBal" style="font-size:12px;color:var(--ink-dim)">checking balance…</div>` : '<div class="rewardLine" style="margin-top:10px"><span>Bud fee</span><b>free</b></div>'}
    <div class="modalBtns"><button class="btn ghost" id="mCancel">Cancel</button><button class="btn mint" id="mBud" ${opts.length ? '' : 'disabled'}>🌱 Bud into S${slot + 1}</button></div>`);
  $('mCancel').onclick = closeModal;
  if (fee) { const [bal, al] = await Promise.all([ercBal(fee.asset), ercAllow(fee.asset, fee.spender)]); if ($('cbBal')) $('cbBal').innerHTML = `Wallet ${fmtAsset(fee.asset, bal)} · ${al >= fee.amount ? '<span style="color:var(--mint)">approved</span>' : '<span style="color:var(--amber)">needs approval first</span>'}`; }
  $('mBud').onclick = async () => {
    const o = opts[Number($('cbSrc').value)], seed = rnd32();
    $('mBud').disabled = true;
    const go = () => o.kind === 'pet' ? sendTx('budFromPet', XSEL.ccBudFromPet, ['uint32', 'uint8', 'uint256', 'uint32'], [w.id, slot, o.id, seed], CC())
      : o.kind === 'cc' ? sendTx('budFromBud', XSEL.ccBudFromBud, ['uint32', 'uint8', 'uint32', 'uint8', 'uint32'], [w.id, slot, o.world, o.slot, seed], CC())
      : sendTx('budFromCampaignBud', XSEL.ccBudFromCampaignBud, ['uint32', 'uint8', 'uint32', 'uint8', 'uint32'], [w.id, slot, o.world, o.slot, seed], CC());
    try {
      await (fee ? payAsset(fee.asset, fee.spender, fee.amount, 'the bud fee', go) : go());
      SND.chime(); playBirthAnim(); closeModal();
      CAMP.clast = { text: `🌱 C${w.id}·S${slot + 1} budded from ${esc(o.label)}.` };
      await refreshPet().catch(() => {}); renderPetPanel();
      await renderCommunityView($('worldsBody'));
    } catch (e) { $('mBud').disabled = false; }
  };
}
async function commTrain(w, slot, btn) {
  const b = w.buds[slot], rung = commRung(w, b);
  if (w.gate) {
    if (rungStatus(b, rung) !== 'open') { toast('Every rung is graduated: take the trial.', 2600); return; }
    if ((b.sinceProbe || 0) && b.lastRung !== rung) { toast(`🔬 Probe R${b.lastRung + 1} first: a rung is probed before switching rungs (the stop rule).`, 3200); return; }
    if ((b.sinceProbe || 0) + 8 > PROBE_DUE) { toast(`🔬 Probe due: a rung trains at most ${PROBE_DUE} races between probes (${b.sinceProbe} so far). Run the probe.`, 3200); return; }
  }
  btn.disabled = true;
  try {
    await sendTx('train', XSEL.ccTrain, ['uint32', 'uint8', 'uint256', 'uint32'], [w.id, slot, rung, 8], CC());
    SND.chime();
    CAMP.clast = { text: `🧠 C${w.id}·S${slot + 1} trained 8 races on R${rung + 1}${w.gate && b.graduated ? `, 1 in ${w.gate.rehearse} a rehearsal of a graduated rung` : ''}.${w.gate ? ' Run the 🔬 probe to graduate it.' : ''}`, replay: true, track: w.rungs[rung], training: true, slot };
    await renderCommunityView($('worldsBody'));
  } catch (e) { btn.disabled = false; }
}
async function commTrial(w, slot, btn) {
  btn.disabled = true;
  let rec;
  try { rec = await sendTx('trial', XSEL.ccTrial, ['uint32', 'uint8'], [w.id, slot], CC()); } catch (e) { btn.disabled = false; return; }
  const lg = receiptLogs(rec, XTOPIC.ccTrial)[0];
  const a = lg ? logArgs(lg, ['uint8', 'uint32', 'bool']) : [slot, 0, false];
  const mean = Number(a[1]), cert = !!a[2];
  if (cert) SND.fanfare(); else SND.sad();
  CAMP.clast = { text: `👻 Trial: mean <b>${(mean / 10).toFixed(1)}</b> vs bar ${(w.bar / 10).toFixed(1)} → ${cert ? '<b style="color:var(--amber)">⭐ CERTIFIED</b>' : '<b style="color:var(--coral)">not yet</b>'}`, replay: true, track: w.trial, slot };
  await renderCommunityView($('worldsBody'));
}
/// The community world's day: its rolled maze (space 2, the dailies world),
/// the daily ghost (DG_WORLD: the IG's BRAIN ghost; DG_BRAIN: the creator's
/// snapshot), and both tiers from the pot (CommunityLoops.tierPayoutFor).
function renderCommDailyCard(w) {
  const d = w.dailies, a = d.feeAsset, left = w.budgetLeft, paid = w.paidToday || 0n;
  // the leaderboard add-on carves its share out of the day's budget at the day's first achiever
  const lbCut = d.lbTopN && !(w.lb && w.lb.reserve > 0n) ? left * BigInt(d.lbShareBps) / 10000n : 0n;
  const potAfter = w.pot - lbCut, leftAfter = left - lbCut;
  const base = tierPayout(potAfter, d.claimBps, d.claimCap, 10000, 0n, leftAfter);
  const ghostT = d.ghostKind ? tierPayout(potAfter, d.claimBps, d.claimCap, d.ghostMultBps, 0n, leftAfter) : 0n;
  const snap = d.ghostKind === 2 && !w.dailyGhost && isMe(w.creator);
  const srcs = snap ? CAMP.comm.worlds.flatMap(x => x.buds.filter(b => b.exists).map(b => ({ world: x.id, slot: b.slot, label: `C${x.id}·S${b.slot + 1}${b.certified ? ' ⭐' : ''}` }))) : [];
  const why = d.ghostKind === 1 ? `the ${w.open ? 'challenge' : 'open world'}'s ghost is not a BRAIN (a TIME_BAR / SCRIPTED ghost has no car to race: base tier only)`
    : d.ghostKind === 2 ? 'the creator has not snapshotted a daily ghost yet (base tier only until then)' : 'the creator chose a solo daily';
  // challenge daily: pick a bud from ANY of your entries of this open world
  const cbuds = w.open ? CAMP.comm.worlds.filter(x => x.parent === w.id).flatMap(x => x.buds.filter(b => b.exists).map(b => ({ world: x.id, slot: b.slot, label: `entry #${x.id} ${esc(x.name || '')} · S${b.slot + 1}${b.certified ? ' ⭐' : ''}` }))) : [];
  const done = w.claimedToday && (!d.ghostKind || !w.dailyGhost || w.ghostClaimedToday);
  const challenge = w.open ? `<div style="display:flex;gap:6px;flex-wrap:wrap;align-items:center;margin-top:10px">
      <span class="rec" style="font-size:12px">🏆 Race with:</span>
      <select id="cwChBud" class="fld" style="width:auto">${cbuds.map((o, i) => `<option value="${i}">${o.label}</option>`).join('')}</select>
      <button class="btn mint small" id="cwChGo" ${cbuds.length ? '' : 'disabled'} title="CommunityLoops.claimChallengeDaily(openWorld, entry, slot)">📅 Race the challenge daily</button>
      ${cbuds.length ? '' : '<span class="rec" style="font-size:11.5px;color:var(--ink-dim)">bud into any entry of this challenge first</span>'}
      ${done ? '<span class="rec" style="font-size:11.5px;color:var(--mint)">✓ your paid tiers for today are taken (re-runs still count for the leaderboard)</span>' : ''}</div>` : '';
  const tgtLine = d.targetMultBps ? `<div class="rec" style="font-size:12.5px;margin-top:6px">⏱ <b>Time target</b>: finish within <b>×${(d.targetMultBps / 10000).toFixed(2)}</b> of today's best possible time${w.target ? ` = <b>${w.target}</b> ticks` : ' (computed at the day\'s first run)'}. A slower finish is not an achievement (the ghost tier is its own bar).</div>` : '';
  const lbHtml = d.lbTopN ? leaderboardHtml(w) : '';
  return renderDailyCard($('cwDailyCard'), {
    loops: CL(), space: 2, dw: w.dw, worldId: w.id, spec: d.maze, day: CAMP.comm.today, ghost: w.dailyGhost || 0n,
    legacyIdx: w.rungs.length ? CAMP.comm.today % w.rungs.length : 0,
    ghostLabel: `<b>${ghostName(w.dailyGhost)}</b> (${DG_NAMES[d.ghostKind]})`, noGhostWhy: why,
    base: fmtAsset(a, base), baseWhat: `${(d.claimBps / 100).toFixed(2)}% of the pot · ${w.mode.winCondition === 2 ? '≥ 1 event' : d.targetMultBps ? `finish ≤ ${w.target || `×${(d.targetMultBps / 10000).toFixed(2)} best`}` : 'finish'}`,
    ghostTier: `${fmtAsset(a, ghostT)} total`, ghostWhat: `×${(d.ghostMultBps / 10000).toFixed(2)} of the base, in total${paid > 0n ? ` (you took ${fmtAsset(a, paid)} today)` : ''}`,
    claimedBase: w.claimedToday, claimedGhost: w.ghostClaimedToday, canRoll: true,
    extra: tgtLine + lbHtml + challenge + (snap ? `<div style="display:flex;gap:6px;flex-wrap:wrap;align-items:center;margin-top:8px">
        <span class="rec" style="font-size:12px">Snapshot one of your buds as the daily ghost (once, forever):</span>
        <select id="cwSnapSrc" class="fld" style="width:auto">${srcs.map((o, i) => `<option value="${i}">${esc(o.label)}</option>`).join('')}</select>
        <button class="btn amber small" id="cwSnap" ${srcs.length ? '' : 'disabled'}>📸 Snapshot ghost</button></div>` : ''),
  }).then(() => {
    if ($('cwSnap')) $('cwSnap').onclick = async () => {
      const o = srcs[Number($('cwSnapSrc').value)]; if (!o) return;
      $('cwSnap').disabled = true;
      try { await sendTx('snapshotDailyGhost', XSEL.clSnapshot, ['uint32', 'uint32', 'uint8'], [w.id, o.world, o.slot], CL()); SND.fanfare(); toast(`📸 ${o.label} is now this world's daily ghost (frozen forever).`); await renderCommunityView($('worldsBody')); }
      catch (e) { $('cwSnap').disabled = false; }
    };
    if ($('cwChGo')) $('cwChGo').onclick = () => { const o = cbuds[Number($('cwChBud').value)]; if (o) commChallengeDaily(w, o, $('cwChGo')); };
    if ($('cwLbClaim')) $('cwLbClaim').onclick = async () => {
      $('cwLbClaim').disabled = true;
      try { await sendTx('claimLeaderboard', XSEL.clLbClaim, ['uint32', 'uint32'], [w.id, w.lbPrev.day], CL()); SND.fanfare(); toast(`🏅 Leaderboard place claimed: ${fmtAsset(d.feeAsset, w.lbPrev.share)}.`); await refreshPet().catch(() => {}); renderPetPanel(); await renderCommunityView($('worldsBody')); }
      catch (e) { $('cwLbClaim').disabled = false; }
    };
  });
}
/// Today's top-N board (distinct best times with the wallet count on each),
/// the reserve, and yesterday's claim (pull after the day closes).
function leaderboardHtml(w) {
  const d = w.dailies, lb = w.lb || { reserve: 0n, keys: [], counts: [] }, n = d.lbTopN;
  let place = 1;
  const rows = lb.keys.map((k, i) => { const c = lb.counts[i], from = place; place += c;
    return `<tr><td>${from === place - 1 ? `#${from}` : `#${from}-${Math.min(place - 1, n)}`}</td><td><b>${k}</b> ticks</td><td>${c} ${c === 1 ? 'wallet' : 'wallets (tie: split)'}</td></tr>`; }).join('');
  const y = w.lbPrev;
  const yLine = y && y.share > 0n ? (y.claimedMe ? `<span class="rec" style="font-size:11.5px;color:var(--mint)">✓ yesterday's place claimed</span>`
    : y.swept ? '' : `<button class="btn amber small" id="cwLbClaim">🏅 Claim yesterday's place · ${fmtAsset(d.feeAsset, y.share)}</button>`) : '';
  return `<div class="card" style="padding:8px 10px;margin-top:8px;background:var(--card)">
    <div class="rec" style="font-size:12.5px">🏅 <b>Leaderboard add-on</b>: ${(d.lbShareBps / 100).toFixed(0)}% of the day's budget is set aside for today's <b>top ${n}</b> best finish times${lb.reserve > 0n ? ` (<b>${fmtAsset(d.feeAsset, lb.reserve)}</b> reserved)` : ' (reserved at the day\'s first finisher)'}.
      It sits <b>on top of</b> the flat daily: every achiever is still paid. Places split equally; ties split their places; claim after the day closes (within ${LB_CLAIM_DAYS} days, then the rest rolls back into the pot).</div>
    ${rows ? `<table style="font-size:12px;margin-top:6px;border-spacing:10px 2px">${rows}</table>` : '<div class="rec" style="font-size:12px;color:var(--ink-dim);margin-top:4px">no finishers yet today</div>'}
    ${yLine ? `<div style="margin-top:6px">${yLine}</div>` : ''}</div>`;
}
/// The run's outcome line (base / ghost tier / time target / payout).
function dailyOutcome(rec, feeAsset) {
  const lg = receiptLogs(rec, XTOPIC.clDailyRun)[0];
  const a = lg ? logArgs(lg, ['uint8', 'uint32', 'uint256', 'bool', 'uint256']) : [0, 0, 0, false, 0n];
  const achieved = !!a[3], paid = BigInt(a[4] || 0), gr = dailyGhostResult(rec);
  const tl = receiptLogs(rec, XTOPIC.clDailyTimed)[0];
  const t = tl ? logArgs(tl, ['uint32', 'uint16', 'uint16']) : null;
  const timeTxt = t ? ` · ⏱ ${Number(t[1]) ? `<b>${Number(t[1])}</b>` : 'DNF'} vs target <b>${Number(t[2])}</b> ticks` : '';
  const text = `${achieved ? '<b style="color:var(--mint)">achieved</b>' : `<b style="color:var(--coral)">${t && Number(t[1]) ? 'too slow' : 'DNF'}</b>`}${timeTxt}${gr ? ` · 👻 ${gr.beat ? '<b style="color:var(--amber)">beat the ghost</b>' : 'the ghost won'}` : ''}${paid > 0n ? ` · +${fmtAsset(feeAsset, paid)} from the pot` : achieved ? ' · nothing paid (already claimed today, or the budget is spent)' : ''}`;
  return { achieved, paid, gr, text, track: Number(a[2]) };
}
async function commDaily(w, slot, btn) {
  btn.disabled = true;
  let rec;
  try { rec = await sendTx('claimDaily', XSEL.clClaimDaily, ['uint32', 'uint8'], [w.id, slot], CL()); } catch (e) { btn.disabled = false; return; }
  const o = dailyOutcome(rec, w.dailies.feeAsset);
  if (o.achieved || (o.gr && o.gr.beat)) SND.fanfare(); else SND.sad();
  CAMP.clast = { text: `📅 Community daily: ${o.text}`, replay: true, track: o.track || w.rungs[CAMP.comm.today % w.rungs.length], slot, ghostName: o.gr ? '👻 Daily Ghost' : undefined };
  await refreshPet().catch(() => {}); renderPetPanel();
  await renderCommunityView($('worldsBody'));
}
/// CommunityLoops.claimChallengeDaily: the open world's daily with a bud from any entry.
async function commChallengeDaily(w, o, btn) {
  btn.disabled = true;
  let rec;
  try { rec = await sendTx('claimChallengeDaily', XSEL.clChallenge, ['uint32', 'uint32', 'uint8'], [w.id, o.world, o.slot], CL()); } catch (e) { btn.disabled = false; return; }
  const r = dailyOutcome(rec, w.dailies.feeAsset);
  if (r.achieved || (r.gr && r.gr.beat)) SND.fanfare(); else SND.sad();
  CAMP.clast = { world: w.id, text: `🏆 Challenge daily (entry #${o.world} S${o.slot + 1}): ${r.text}`, replay: true, track: r.track, slot: o.slot, ghostName: r.gr ? '👻 The Inverted Ghost' : undefined };
  await refreshPet().catch(() => {}); renderPetPanel();
  await renderCommunityView($('worldsBody'));
}
async function commReplay(w, last) {
  const lr = await chGetLastRace();
  const track = await chGetTrack(last.track || w.trial);
  const name = `C${w.id}·S${(last.slot || 0) + 1}`;
  playReplay(lr, 0, { track, training: !!last.training, meta: { 0: { name, color: '#59d5ff' }, 1: { name: last.ghostName || '👻 Ghost', color: '#c9d1e6' } },
    world: { title: `🪐 #${w.id} ${w.name}`, intro: `${esc(name)}: ${String(last.text).replace(/<[^>]+>/g, '')}`, onDone: () => toast(String(last.text).replace(/<[^>]+>/g, ''), 2600) } });
}

// ---- register a world (normal or open-curriculum / IG) ----
const DEFAULT_DAILIES = { enabled: true, feeAsset: 1, budFee: '2', ownerFeeBps: 1000, claimBps: 500, claimCap: '0', budgetBps: 2000, maze: 'movement', ghostKind: 0, ghostMult: '2',
  target: '0', lbOn: false, lbShare: '20', lbTopN: '3' };
/// The dailies form (world creation + entry submission). v2 adds the daily
/// RACE: a maze style (DailyMazeSpec, validated against the world's ModeSpec:
/// every placed class must be declared), the daily ghost kind and the ghost
/// tier multiple (1.0001-3.00x; 0 without a ghost). `opts.entry` offers the
/// Inverted Ghost's BRAIN ghost (DG_WORLD is entry-only).
function dailiesFormHtml(prefix, opts = {}) {
  const d = DEFAULT_DAILIES, open = !!opts.open;
  return `<div class="sectionTitle" style="margin:14px 0 4px">${open ? 'Challenge daily' : 'Dailies'} <span style="font-weight:600;letter-spacing:0;text-transform:none">· chosen once, at creation (immutable)</span></div>
    ${open ? '<div class="rec" style="font-size:12px;color:var(--ink-dim);margin-bottom:6px">🏆 The challenge daily is THE daily of every entry (entries have none of their own): any player races it with a bud from <b>any</b> entry of this challenge, once per day. It needs a daily maze (an open world has no rungs). Its pot takes deposits from anyone and, <b>once your ghost is beaten</b>, every entry bud pays the bud fee below (your owner share + the pot); while the ghost is live, entry buds pay your ghost fee into the winner pot instead.</div>' : ''}
    <div class="formGrid">
      <label class="full" style="display:flex;gap:8px;align-items:center;flex-direction:row"><input type="checkbox" id="${prefix}DOn" ${d.enabled ? 'checked' : ''} style="width:auto"> Run a ${open ? 'challenge daily' : 'daily pot'} for this ${open ? 'challenge' : 'world'}</label>
      <label>Asset<select id="${prefix}DAsset"><option value="1" selected>BYTES</option><option value="0">CDT</option></select></label>
      <label title="${open ? 'Charged on every ENTRY bud once the ghost is beaten (funds the pot, minus your owner share)' : 'Charged on every bud into this world (funds the pot, minus your owner share)'}">Bud fee${open ? ' (after the win)' : ''}<input id="${prefix}DFee" value="${d.budFee}"></label>
      <label title="Your cut of every bud fee (pull-claimed), 0-100%">Owner share %<input id="${prefix}DOwner" value="${d.ownerFeeBps / 100}"></label>
      <label title="Each achieved daily pays this % of the pot (the BASE tier)">Per-claim % of pot<input id="${prefix}DClaim" value="${d.claimBps / 100}"></label>
      <label title="Max base payout per claim (0 = no cap; the ghost tier's cap scales with its multiple)">Per-claim cap<input id="${prefix}DCap" value="${d.claimCap}"></label>
      <label title="At most this % of the pot pays out per day (must be ≥ per-claim %)">Daily budget % of pot<input id="${prefix}DBudget" value="${d.budgetBps / 100}"></label>
      <label class="full" title="A fresh maze every day in this style, generated on chain from (world, day): identical for everyone, never trained on">Today's track<select id="${prefix}DMaze">
        ${open ? '' : '<option value="">Rung rotation (no daily maze)</option>'}${Object.entries(MAZE_PRESETS).map(([k, v]) => `<option value="${k}" ${k === d.maze ? 'selected' : ''}>${v.label}</option>`).join('')}</select></label>
      <label title="Who the daily races head-to-head (contact on). No SCRIPTED daily ghost: a script is track-specific and the track changes daily">Daily ghost<select id="${prefix}DGhost">
        <option value="0">None (solo daily, base tier only)</option>${open ? `<option value="1">The Inverted Ghost (this challenge's BRAIN ghost; solo if it is a TIME_BAR / SCRIPTED)</option>` : ''}<option value="2">Snapshot of one of my buds (taken once, after creation)</option></select></label>
      <label title="The GHOST tier pays the base formula × this, in total (1.0001-3.00)">Ghost tier ×<input id="${prefix}DMult" value="${d.ghostMult}"></label>
      <label title="TIME TARGET: the daily only counts if the bud finishes within this multiple of the day's best possible time (the maze's time-optimal finish). 0 = off; otherwise 1.00-5.00. Racing worlds only.">Time target (× best time, 0 = off)<input id="${prefix}DTarget" value="${d.target}"></label>
      <label class="full" style="display:flex;gap:8px;align-items:center;flex-direction:row" title="An OPTIONAL add-on on top of the flat daily (never a replacement): a share of each day's budget is reserved for that day's fastest finishers."><input type="checkbox" id="${prefix}DLbOn" ${d.lbOn ? 'checked' : ''} style="width:auto"> 🏅 Leaderboard add-on (on top of the flat daily)</label>
      <label title="Share of the day's budget reserved for the day's top N (1-50%). The rest keeps paying every achiever the flat daily.">Leaderboard share % of budget<input id="${prefix}DLbShare" value="${d.lbShare}"></label>
      <label title="How many places are paid (1-10): equal places, ties split, pulled after the day closes; unclaimed places roll back to the pot after ${LB_CLAIM_DAYS} days">Top N<input id="${prefix}DLbN" value="${d.lbTopN}"></label>
    </div>
    <div style="display:flex;gap:12px;align-items:flex-start;margin-top:6px"><canvas id="${prefix}DPrev" style="border-radius:8px"></canvas><div class="rec" id="${prefix}DHint" style="font-size:12px;color:var(--ink-dim);flex:1"></div></div>`;
}
/// Live preview of the chosen maze style (a sample day, via the byte-exact
/// WorldMazeGen port) + DailyMazeLib.validate against the world's ModeSpec.
async function bindDailiesForm(prefix, mode, requireDeclared) {
  const upd = async () => {
    const k = $(prefix + 'DMaze') ? $(prefix + 'DMaze').value : '';
    const spec = mazeSpecObj(mazeSpecTuple(k ? MAZE_PRESETS[k].spec : {}));
    const gk = Number($(prefix + 'DGhost').value), mult = Number($(prefix + 'DMult').value) || 0;
    $(prefix + 'DMult').disabled = gk === 0;
    const ev = (mode || {}).winCondition === 2, tgt = Number($(prefix + 'DTarget').value) || 0;
    const lbOn = $(prefix + 'DLbOn').checked, lbS = Number($(prefix + 'DLbShare').value) || 0, lbN = Number($(prefix + 'DLbN').value) || 0;
    $(prefix + 'DLbShare').disabled = !lbOn; $(prefix + 'DLbN').disabled = !lbOn;
    const okTgt = tgt === 0 || (!ev && tgt >= 1 && tgt <= 5);
    const okLb = !lbOn || (!ev && lbS > 0 && lbS <= 50 && lbN >= 1 && lbN <= 10 && Number.isInteger(lbN));
    const okSpec = mazeSpecValid(spec, mode || { winCondition: 0, tileClasses: [] }, requireDeclared);
    const okMult = gk === 0 || (mult > 1 && mult <= 3);
    let prev = null;
    if (spec.w && okSpec && await ensureEngine() && ENGINE.worldMaze) {
      const day = Math.floor(nowChain() / 86400);
      const r = ENGINE.worldMaze.roll(2, 999, day, spec);
      if (r.ok) prev = r;
    }
    const cv = $(prefix + 'DPrev');
    if (cv) { if (prev) drawTilesTo(cv, prev.w, prev.h, Array.from(prev.tiles), 150, 150); else { cv.width = 0; cv.height = 0; } }
    const h = $(prefix + 'DHint'); if (!h) return;
    h.innerHTML = `${spec.w ? `🌀 <b>${mazeLine(spec)}</b>${prev ? ' · a sample day shown (each day rolls its own)' : ''}` : '📅 the daily races the world\'s rungs in rotation'}
      ${okSpec ? '' : '<br><b style="color:var(--coral)">✗ this style places a tile class this world does not declare (or needs carry): BadDailies</b>'}
      <br>👻 ${DG_NAMES[gk]}${gk ? ` · ghost tier ×${mult.toFixed(2)} of the base, in total${okMult ? '' : ' <b style="color:var(--coral)">(must be above 1.00 and at most 3.00)</b>'}` : ''}
      ${gk === 2 ? '<br><span style="font-size:11.5px">After creating the world, snapshot one of your community buds from its 📅 daily card (set-once).</span>' : ''}
      <br>⏱ ${tgt ? `time target: finish within <b>×${tgt.toFixed(2)}</b> of each day's best possible time, or the run does not count` : 'no time target: any finish counts'}${okTgt ? '' : ' <b style="color:var(--coral)">(1.00-5.00, racing worlds only)</b>'}
      <br>🏅 ${lbOn ? `leaderboard: <b>${lbS}%</b> of each day's budget for the day's <b>top ${lbN}</b> times, <b>on top of</b> the flat daily (achievers are still paid)` : 'no leaderboard: the flat daily only'}${okLb ? '' : ' <b style="color:var(--coral)">(share 1-50%, top 1-10, racing worlds only)</b>'}
      <br><span style="font-size:11.5px">Future idea (not built): per-ELO-bracket boards ("top 3 of each rating band").</span>`;
  };
  ['DMaze', 'DGhost', 'DMult', 'DOn', 'DTarget', 'DLbOn', 'DLbShare', 'DLbN'].forEach(f => { const el = $(prefix + f); if (el) el.onchange = el.oninput = upd; });
  await upd();
}
function readDailies(prefix) {
  const on = $(prefix + 'DOn') && $(prefix + 'DOn').checked;
  if (!on) return NO_DAILIES();
  const asset = Number($(prefix + 'DAsset').value);
  const k = $(prefix + 'DMaze').value, gk = Number($(prefix + 'DGhost').value);
  const lbOn = $(prefix + 'DLbOn').checked;
  return [true, asset, toUnits(asset, $(prefix + 'DFee').value), Math.round(Number($(prefix + 'DOwner').value) * 100),
    Math.round(Number($(prefix + 'DClaim').value) * 100), toUnits(asset, $(prefix + 'DCap').value), Math.round(Number($(prefix + 'DBudget').value) * 100),
    mazeSpecTuple(k ? MAZE_PRESETS[k].spec : null), gk, gk ? Math.round(Number($(prefix + 'DMult').value) * 10000) : 0,
    Math.round((Number($(prefix + 'DTarget').value) || 0) * 10000),
    lbOn ? Math.round(Number($(prefix + 'DLbShare').value) * 100) : 0, lbOn ? Math.round(Number($(prefix + 'DLbN').value)) : 0];
}
const NO_DAILIES = () => [false, 0, 0n, 0, 0, 0n, 0, mazeSpecTuple(null), 0, 0, 0, 0, 0];
/// DIFFICULTY = a multiple of the trial's BEST TIME (owner direction
/// 2026-09-28). Today the multiple is folded into the world's Trial bar at
/// registration (bar = best time × mult, ×10 fixed point); if InvertedGhost
/// takes the multiple at posting instead (in flight in another lane), only
/// this and postGhostChallenge change.
function barFromDifficulty(bestTime, mult) { return Math.max(1, Math.round(bestTime * mult * 10)); }
function difficultyBand(mult) {
  return mult < 1.1 ? '🔥 brutal (near-perfect play)' : mult <= 1.4 ? '⚖️ strict (grind-proof edge)' : mult <= 1.9 ? '🙂 moderate' : '🎲 lenient (grindable under free retries, finding #32)';
}
const ZERO_MODE = () => [0, 0, 0, false, 0, 0, 0, false, 0, 0, false, new Uint8Array(0), false, 0, false, 0];
async function openRegisterWorld(opts = {}) {
  const c = CAMP.comm || await loadCommunity();
  const tracks = c.tracks;
  if (!tracks.length) {
    showModal(`<h2>🪐 Register a world</h2><div class="sub">A world is built from <b>your own published tracks</b> (WorldRegistry checks Workshop.publisherOf). Publish a few tracks from the <b>BUILD</b> tab first: at least one rung and a separate trial track.</div>
      <div class="modalBtns"><button class="btn ghost" id="mCancel">Close</button><button class="btn mint" id="mBuild">Go to BUILD</button></div>`);
    $('mCancel').onclick = closeModal; $('mBuild').onclick = () => { closeModal(); switchTab('build'); };
    return;
  }
  let open = !!opts.open;
  const draw = () => {
    showModal(`<h2>🪐 Register a ${open ? 'open-curriculum (Inverted Ghost)' : ''} world</h2>
      <div class="sub">${open ? 'You post only the <b>trial side</b>: players compete by submitting curricula (entry worlds) and you post the ghost from the 👻 view.'
        : 'Pick your rungs (the curriculum, in order) and a separate <b>trial track</b> (never a rung: certification is transfer).'}</div>
      <div class="formGrid">
        <label class="full" style="display:flex;gap:8px;align-items:center;flex-direction:row"><input type="checkbox" id="rwOpen" ${open ? 'checked' : ''} style="width:auto"> Open curriculum (Inverted Ghost toggle)</label>
        <label class="full">Name<input id="rwName" maxlength="40" value="${open ? 'Ghost Gauntlet' : 'My World'}"></label>

        <label class="full">Trial track<select id="rwTrial">${tracks.map(t => `<option value="${t.trackId}" data-par="${t.par}">#${t.trackId} · ${esc(t.name)} · par ${t.par}</option>`).join('')}</select></label>
        <label title="Difficulty as a MULTIPLE OF THE BEST TIME: the Trial bar is best time × this (lower = harder; 1.0 = perfect play)">Difficulty (× best time)<input id="rwMult" value="1.35"></label>
        <label title="Score of a DNF race; must exceed the track's finish steps">DNF sentinel<input id="rwDnf" value="100"></label>
        <label title="Per-race tick budget (0 = engine default)">Max ticks<input id="rwTicks" value="0"></label>
        <label>Win condition<select id="rwWin"><option value="0">FINISH_ORDER (racing)</option></select></label>
      </div>
      <div class="rec" id="rwBarHint" style="font-size:12px;color:var(--ink-dim);margin-top:6px"></div>
      ${open ? '' : rungBuilderHtml('rw', tracks)}
      ${dailiesFormHtml('rw', { open })}
      ${open ? '<div class="rec" style="font-size:12px;color:var(--ink-dim);margin-top:6px">📅 Entries have <b>no dailies of their own</b>: they are track cohorts for beating your ghost. Every entry bud pays YOUR world: the ghost fee into the winner pot while it is live, then this challenge daily\'s bud fee (or only your owner share of the ghost fee, if you run no challenge daily).</div>' : ''}
      <div class="modalBtns"><button class="btn ghost" id="mCancel">Cancel</button><button class="btn mint" id="mReg" style="flex:2">Register world</button></div>`);
    $('mCancel').onclick = closeModal;
    $('rwOpen').onchange = () => { open = $('rwOpen').checked; draw(); };
    const rb = open ? null : bindRungBuilder('rw', tracks);
    const hint = () => {
      const par = Number($('rwTrial').selectedOptions[0].dataset.par);
      const mult = Number($('rwMult').value) || 0, bar = barFromDifficulty(par, mult), dnf = Number($('rwDnf').value) || 0;
      // barSane band (CampaignLib.barSane, racing): dnf > par, bar < dnf*10, bar*maxSpeed >= par*10.
      const warn = dnf <= par ? 'DNF must exceed the best time' : bar >= dnf * 10 ? 'bar at/above DNF×10: an all-DNF car would pass' : mult < 1 ? 'faster than the best time: only boost pads could make it' : '';
      $('rwBarHint').innerHTML = `Best time (par) <b>${par}</b> ticks × <b>${mult.toFixed(2)}</b> → Trial bar <b>mean ≤ ${(bar / 10).toFixed(1)}</b> steps
        · ${difficultyBand(mult)}${warn ? ` · <b style="color:var(--coral)">${warn}</b>` : ''}.
        Owner guidance: the strict edge (≈×1.2-1.4) is grind-proof under free retries; calibrate with <code>test/CalibrateTrialSim.t.sol</code> for real stakes.
        ${open ? '<br>👻 On an open world this bar only binds a <b>BRAIN</b> ghost (and EVENT_COUNT worlds): a TIME_BAR or SCRIPTED ghost takes its own multiple of the best time when you post it.' : ''}`;
    };
    $('rwTrial').onchange = hint; $('rwMult').oninput = hint; $('rwDnf').oninput = hint;
    hint();
    bindDailiesForm('rw', { winCondition: 0, tileClasses: [] }, true);
    $('mReg').onclick = async () => {
      const trial = Number($('rwTrial').value), dnf = Number($('rwDnf').value), ticks = Number($('rwTicks').value);
      const bar = barFromDifficulty(Number($('rwTrial').selectedOptions[0].dataset.par), Number($('rwMult').value) || 0);
      const name = $('rwName').value.trim() || 'Untitled';
      const dail = readDailies('rw');
      if (!open && (!rb.items.length || rb.items.some(it => it.src === 'ws' && it.trackId === trial))) { toast(rb.items.length ? 'The trial track cannot also be a rung.' : 'Add at least one rung.'); return; }
      $('mReg').disabled = true;
      try {
        let n;
        if (open) await sendTx('registerOpenWorldFull', XSEL.wrRegisterOpenFull, ['uint256', 'uint32', 'uint16', 'uint16', 'string', MODE_T, DAILIES_T], [trial, bar, dnf, ticks, name, ZERO_MODE(), dail], WR());
        else {
          const order = await materializeRungs(rb.items);
          await sendTx('registerWorldFull', XSEL.wrRegisterFull, ['uint256[]', 'uint256', 'uint32', 'uint16', 'uint16', 'string', MODE_T, DAILIES_T], [order, trial, bar, dnf, ticks, name, ZERO_MODE(), dail], WR());
          n = await call1(WR(), XSEL.wrCount, [], [], 'uint32');
          await armGate(n, rb.items, rb.gate());
        }
        SND.fanfare(); closeModal(); toast(`🪐 "${esc(name)}" is registered${!open && rb.gate() ? ' with the probe-gated curriculum' : ''}.`);
        n = n || await call1(WR(), XSEL.wrCount, [], [], 'uint32'); CAMP.csel = n;
        if (open && typeof openPostChallenge === 'function') { CAMP.view = 'ig'; await renderWorldsBody(); return openPostChallenge(n); }
        CAMP.view = 'community'; await renderWorldsBody();
      } catch (e) { $('mReg').disabled = false; }
    };
  };
  draw();
}
window.renderCommunityView = renderCommunityView;

// ---- the probe-gated curriculum on community / entry worlds (owner ruling
// 2026-10-03 B; research/inverted-ghost.md §12): FAMILY rungs (FamilyTracks:
// a built-in generator family + kind + seed, probed on fresh draws of the
// family) or YOUR Workshop tracks (probed on held-out race seeds: SELF), and
// the campaign's gate (CommunityCampaign.armCurriculum) on by default.
const FT = () => RPC.addr.familyTracks;
const FAMILIES = [
  { f: 1, name: 'FLOW', note: 'the W1 movement families', kinds: [[0, 'TURNS · corridors + corners'], [2, 'J3 · three speed junctions'], [3, 'GOO · road vs goo junctions'], [1, 'J1 · one junction (6 layouts)'], [4, 'TRIAL · lead-in + mixed junctions']] },
  { f: 2, name: 'SPEED', note: 'W2: boost lanes, fast vs goo', kinds: [[11, 'SBOOST · boost-lane junctions'], [12, 'SSLICK · fast vs goo'], [13, 'STRIAL · the composite']] },
  { f: 3, name: 'HURDLE', note: 'W3: needs a kind-3 (JUMP) brain', kinds: [[14, 'HRUN · hurdle runs'], [15, 'HJUNC · hurdle junctions'], [16, 'HJOG · east jumps'], [17, 'HTRIAL2 · the composite']] },
  { f: 4, name: 'CRATE', note: 'W4: needs a kind-3 (SHOOT) brain', kinds: [[18, 'CRUN · crate runs'], [19, 'CJUNC · crate junctions'], [20, 'CJOG · east shots'], [21, 'CTRIAL2 · the composite']] },
  { f: 5, name: 'DELIVERY', note: 'W5: EVENT_COUNT carry worlds', kinds: [[22, 'DSLOW · item + deposit on slow lane heads'], [23, 'DLANE · fast or slow lane heads'], [24, 'DTRIAL · the composite'], [0, 'DAILY · the W5 daily-maze family']] },
  { f: 6, name: 'FARM', note: 'W6: EVENT_COUNT harvest worlds', kinds: [[25, 'FFIELD · plot pockets east of a run'], [26, 'FTRIAL · the composite'], [0, 'DAILY · the W6 daily-maze family']] },
];
const famName = (f, k) => { const F = FAMILIES.find(x => x.f === f); const K2 = F && F.kinds.find(x => x[0] === k); return `${F ? F.name : 'F' + f}·${K2 ? K2[1].split(' ')[0] : k}`; };
/// The campaign's measured gate (WorldBuilder.gate()): 6 probe + 8 review
/// races at greedy nerves, each within 1.5x the draw's best time, rehearse 1
/// in 4, NN alpha 6_250 -> 3_125 after the first graduation.
const GATE_DEFAULT = [6, 8, 0, 4, 15000, 3125];
/// The campaign's W1 lessons as family rungs (MEASURED, research/inverted-ghost.md §12).
const W1_LESSON_RUNGS = [{ src: 'fam', f: 1, k: 0, seed: 16 }, { src: 'fam', f: 1, k: 2, seed: 25 }, { src: 'fam', f: 1, k: 3, seed: 9 }];

function rungItemLabel(it, tracks) {
  if (it.src === 'fam') return `🧬 ${famName(it.f, it.k)} #${it.seed}`;
  const t = tracks.find(x => x.trackId === it.trackId);
  return `🛠 #${it.trackId}${t ? ` · ${esc(t.name)} · par ${t.par}` : ''}`;
}
/// The curriculum builder: an ordered rung list (family draws and/or your
/// Workshop tracks) + the probe-gate toggle.
function rungBuilderHtml(prefix, tracks) {
  return `<div class="sectionTitle" style="margin:12px 0 4px">Curriculum <span style="font-weight:600;letter-spacing:0;text-transform:none">· rungs in training order (1-12)</span></div>
    <div id="${prefix}RList" style="display:grid;gap:4px;padding:6px;border:1px solid var(--line);border-radius:8px;min-height:30px"></div>
    <div class="formGrid" style="margin-top:6px">
      <label>Family<select id="${prefix}RFam">${FAMILIES.map(F => `<option value="${F.f}">${F.name} · ${F.note}</option>`).join('')}</select></label>
      <label>Kind<select id="${prefix}RKind"></select></label>
      <label title="Which draw of the family (0-99 recommended: the probe pools are draws 100+)">Seed<input id="${prefix}RSeed" value="0"></label>
      <label style="justify-content:flex-end"><button class="btn cyan small" id="${prefix}RAddFam" type="button">＋ Family rung</button></label>
      <label class="full">…or one of your Workshop tracks<div style="display:flex;gap:6px"><select id="${prefix}RWs" style="flex:1">${tracks.map(t => `<option value="${t.trackId}">#${t.trackId} · ${esc(t.name)} · par ${t.par}</option>`).join('')}</select>
        <button class="btn ghost small" id="${prefix}RAddWs" type="button" ${tracks.length ? '' : 'disabled'}>＋ Workshop rung</button>
        <button class="btn ghost small" id="${prefix}RW1" type="button" title="TURNS #16, J3 #25, GOO #9: the campaign's measured W1 lessons">W1 lessons preset</button></div></label>
    </div>
    <div style="display:flex;gap:12px;align-items:flex-start;margin-top:6px"><canvas id="${prefix}RPrev" style="border-radius:8px"></canvas><div class="rec" id="${prefix}RHint" style="font-size:12px;color:var(--ink-dim);flex:1"></div></div>
    <label style="display:flex;gap:8px;align-items:center;flex-direction:row;margin-top:8px;font-weight:700"><input type="checkbox" id="${prefix}Gate" checked style="width:auto">
      🎓 Probe-gated curriculum (the campaign's rules: stop before overtraining)</label>
    <div class="formGrid"><label title="Each probe race must finish within this multiple of its draw's best time (the campaign uses 1.5)">Probe bar (× best time)<input id="${prefix}GateMult" value="1.5"></label></div>
    <div class="rec" id="${prefix}GateHint" style="font-size:12px;color:var(--ink-dim)"></div>`;
}
function bindRungBuilder(prefix, tracks) {
  const items = [];
  const kinds = () => { const F = FAMILIES.find(x => x.f === Number($(prefix + 'RFam').value)); $(prefix + 'RKind').innerHTML = F.kinds.map(k => `<option value="${k[0]}">${k[1]}</option>`).join(''); };
  const preview = async (it) => {
    const cv = $(prefix + 'RPrev'); if (!cv) return;
    if (it && it.src === 'fam' && await ensureEngine() && ENGINE.worldMaze) {
      const g = it.f <= 4 ? ENGINE.worldMaze.flowTiles(it.k, it.seed) : ENGINE.worldMaze.familyGen(it.f, it.seed >>> 0);
      drawTilesTo(cv, g.w, g.h, Array.from(g.tiles), 150, 150);
    } else { cv.width = 0; cv.height = 0; }
  };
  const draw = () => {
    $(prefix + 'RList').innerHTML = items.length ? items.map((it, i) => `<div style="display:flex;gap:6px;align-items:center;font-size:12.5px;font-weight:700">
        <span style="min-width:28px">R${i + 1}</span><span style="flex:1">${rungItemLabel(it, tracks)}</span>
        <span class="chipTag ${it.src === 'fam' ? 'cy' : ''}" title="${it.src === 'fam' ? 'probed on FRESH draws of its family (the canonical pool, never trained)' : 'probed on HELD-OUT race seeds of the track itself'}">${it.src === 'fam' ? 'fresh-draw probe' : 'held-out seeds'}</span>
        <button class="btn ghost small" data-rup="${i}" type="button" ${i ? '' : 'disabled'}>↑</button><button class="btn ghost small" data-rdel="${i}" type="button">✕</button></div>`).join('')
      : '<span class="rec" style="font-size:12px;color:var(--ink-dim)">no rungs yet: add family rungs (recommended) or your Workshop tracks</span>';
    $(prefix + 'RList').querySelectorAll('[data-rup]').forEach(b => b.onclick = () => { const i = Number(b.dataset.rup); [items[i - 1], items[i]] = [items[i], items[i - 1]]; draw(); });
    $(prefix + 'RList').querySelectorAll('[data-rdel]').forEach(b => b.onclick = () => { items.splice(Number(b.dataset.rdel), 1); draw(); });
    const g = $(prefix + 'Gate').checked, nf = items.filter(x => x.src === 'fam').length;
    $(prefix + 'GateMult').disabled = !g;
    $(prefix + 'RHint').innerHTML = nf ? `🧬 ${nf} family ${nf === 1 ? 'rung' : 'rungs'}: public draws (anyone may use them; no Workshop publishing). Registering creates each draw once on chain.` : 'Family rungs are the recommended source: their probes race fresh, never-trained draws of the same family.';
    $(prefix + 'GateHint').innerHTML = g ? `Each rung <b>graduates</b> on a 🔬 probe (${GATE_DEFAULT[0]} eval races + ${GATE_DEFAULT[1]} review races on earlier rungs), then <b>locks</b> against training; a rung trains at most 16 races between probes; graduated rungs are <b>rehearsed</b> 1 race in ${GATE_DEFAULT[3]} at half the NN alpha; the trial opens once every rung graduated. Set once, at creation.`
      : '<b style="color:var(--amber)">Ungated:</b> players may train any rung any number of times (full TD): they must find the stopping point themselves (NN buds overtrain and forget earlier rungs: §12 measured 3-7% of ungated buds keep every lesson vs 96% gated).';
  };
  $(prefix + 'RFam').onchange = () => { kinds(); };
  kinds();
  $(prefix + 'RAddFam').onclick = () => {
    if (items.length >= 12) return;
    const it = { src: 'fam', f: Number($(prefix + 'RFam').value), k: Number($(prefix + 'RKind').value), seed: (Number($(prefix + 'RSeed').value) || 0) >>> 0 };
    items.push(it); draw(); preview(it);
  };
  $(prefix + 'RAddWs').onclick = () => { if (items.length >= 12) return; const id = Number($(prefix + 'RWs').value); if (id || id === 0) { items.push({ src: 'ws', trackId: id }); draw(); preview(null); } };
  $(prefix + 'RW1').onclick = () => { for (const it of W1_LESSON_RUNGS) if (items.length < 12) items.push(Object.assign({}, it)); draw(); preview(items[items.length - 1]); };
  $(prefix + 'Gate').onchange = draw;
  draw();
  return {
    items,
    gate: () => ($(prefix + 'Gate').checked ? [GATE_DEFAULT[0], GATE_DEFAULT[1], GATE_DEFAULT[2], GATE_DEFAULT[3], Math.round((Number($(prefix + 'GateMult').value) || 1.5) * 10000), GATE_DEFAULT[5]] : null),
  };
}
/// Family rungs -> on-chain track ids (FamilyTracks.draw: registered once,
/// cached; a draw that exists is just read).
async function materializeRungs(items) {
  const ids = [];
  for (const it of items) {
    if (it.src === 'ws') { ids.push(it.trackId); continue; }
    let r = await rcall(FT(), XSEL.ftDrawIdOf, ['uint8', 'uint8', 'uint32'], [it.f, it.k, it.seed], ['bool', 'uint256']);
    if (!r[0]) {
      await sendTx('draw', XSEL.ftDraw, ['uint8', 'uint8', 'uint32'], [it.f, it.k, it.seed], FT());
      r = await rcall(FT(), XSEL.ftDrawIdOf, ['uint8', 'uint8', 'uint32'], [it.f, it.k, it.seed], ['bool', 'uint256']);
    }
    ids.push(Number(r[1]));
  }
  return ids;
}
/// Arm the gate on a world just registered: build each family's canonical
/// probe pool if nobody has yet (FamilyTracks.buildPool), then
/// CommunityCampaign.armCurriculum (creator, set once, before any training).
async function armGate(worldId, items, gate) {
  if (!gate) return;
  const fams = items.map(it => (it.src === 'fam' ? (it.f << 8) | it.k : 0));
  for (const it of items) {
    if (it.src !== 'fam') continue;
    const pool = await call1(FT(), XSEL.ftPoolOf, ['uint8', 'uint8'], [it.f, it.k], 'uint256[]').catch(() => []);
    if (!pool.length) await sendTx('buildPool', XSEL.ftBuildPool, ['uint8', 'uint8'], [it.f, it.k], FT());
  }
  await sendTx('armCurriculum', XSEL.ccArm, ['uint32', 'uint16[]', GATE_T], [worldId, fams, gate], CC());
}
/// Run a community bud's rung PROBE (eval only): the Probe event carries every
/// race's steps and bar (the same event as WorldCampaign's).
async function commProbe(w, slot, btn) {
  const b = w.buds[slot], rung = commRung(w, b);
  if (btn) { btn.disabled = true; btn.textContent = '⏳'; }
  let rec;
  try { rec = await sendTx('probe', XSEL.ccProbe, ['uint32', 'uint8', 'uint256'], [w.id, slot, rung], CC()); }
  catch (e) { if (btn) { btn.disabled = false; btn.textContent = '🔬 Probe'; } return; }
  const lg = receiptLogs(rec, TOPIC.probe)[0];
  const a = lg ? logArgs(lg, ['uint8', 'uint256', 'bool', 'bool', 'uint16[]', 'uint16[]']) : [slot, rung, false, false, [], []];
  const passed = !!a[2], grad = !!a[3], steps = (a[4] || []).map(Number), bars = (a[5] || []).map(Number);
  const ev = w.mode && w.mode.winCondition === 2;
  if (grad) SND.fanfare(); else if (passed) SND.chime(); else SND.sad();
  CAMP.clast = { text: `🔬 Probe R${rung + 1}: ${passed ? (grad ? '<b style="color:var(--mint)">🎓 GRADUATED</b>' : '<b style="color:var(--mint)">passed</b>') : '<b style="color:var(--coral)">not yet</b>'} (${steps.length} races)`, replay: true, track: w.rungs[rung], slot };
  const nCur = w.gate.probeRaces;
  const rows = steps.map((st, i) => `<tr><td>${i < nCur ? `R${rung + 1} ${w.selfMask & (1 << rung) ? 'held-out seed' : 'fresh draw'}` : 'review'}</td><td>${ev ? st : st ? st : 'DNF / over'}</td><td>${ev ? '≥' : '≤'} ${bars[i]}</td><td>${(ev ? st >= bars[i] : st && st <= bars[i]) ? '✅' : '❌'}</td></tr>`).join('');
  const allDone = grad && w.rungs.every((_, i) => i === rung || ((b.graduated >> i) & 1));
  showModal(`<h2>🔬 Probe · C${w.id}·S${slot + 1} · R${rung + 1}</h2>
    <div class="sub">Eval-only races (never trained) on ${w.selfMask & (1 << rung) ? 'the rung track with held-out race seeds' : 'fresh draws of the rung\'s family'}, then review races on the rungs it already graduated. Every race must ${ev ? `score at least ${w.gate.probeMult} events` : `finish within ${(w.gate.probeMult / 10000).toFixed(2)}× that draw's best time`}; the probe stops at the first miss.</div>
    <table class="probeTbl" style="width:100%;margin-top:8px;font-size:12.5px"><tr><th>race</th><th>${ev ? 'events' : 'steps'}</th><th>bar</th><th></th></tr>${rows}</table>
    <div class="rewardLine" style="margin-top:8px"><span>Result</span><b style="color:${passed ? 'var(--mint)' : 'var(--coral)'}">${grad ? `🎓 R${rung + 1} graduated: locked, ${rung + 1 < w.rungs.length ? `R${rung + 2} opens` : 'the curriculum is complete'}` : passed ? 'passed (already graduated: no change)' : 'not yet: keep training this rung (or rebirth a stuck bud)'}</b></div>
    ${allDone ? `<div class="sub" style="margin-top:8px;color:var(--amber)"><b>🎓 Every rung graduated. ${w.parent ? 'Take on the ghost!' : 'Try the Trial!'}</b></div>` : ''}
    <div class="modalBtns"><button class="btn mint" id="mCancel">${allDone ? 'To the trial' : 'Back to training'}</button></div>`);
  $('mCancel').onclick = closeModal;
  await renderCommunityView($('worldsBody'));
}
/// The rung a community bud trains / probes now: gated -> its lowest open rung;
/// ungated -> the picked rung.
function commRung(w, b) {
  const picked = (CAMP.crung && CAMP.crung[w.id]) || 0;
  if (!w.gate || !b) return picked;
  if (rungStatus(b, picked) === 'open') return picked;
  for (let i = 0; i < w.rungs.length; i++) if (rungStatus(b, i) === 'open') return i;
  return picked;
}

// ============================================================ Inverted Ghost
// research/inverted-ghost.md: a world's creator posts only the TRIAL side (an
// open-curriculum world) plus a GHOST (TIME_BAR / BRAIN / SCRIPTED); players
// compete on CURRICULUM DESIGN by submitting entry worlds. Buds into an
// enrolled entry pay the poster's fee (owner share + pot); the first
// fresh-lineage bud to certify wins the pot (50/50 author / player).
const IGSEL = {
  // postChallenge(uint32,GhostSpec{..., uint16 multipleBps},Terms) — the
  // multiple-of-best-time ABI (the only one deployed since the merge)
  post: '6fa3bdf8', ghostTrialOf: '91db6867', difficulty: 'a27c2e75', enroll: '5d259ff0', info: '35e72917', ghostOf: '95858d62', live: '3b17b4ea',
  certCount: '8d6dfb60', certAt: '2c8279dc', fewestRaces: '9870ea4f', fewestEntry: '332d0c6c',
  owed: 'ef8b593c', claim: '04951891', enrolled: 'e59d65eb', copied: 'c1db525d', ticks: 'f42bc081',
  provenance: '14c566b6', brainOn: '4edb00b7',
  // QRaceEngine
  validateScript: '819a2654',
};
const GHOST_KINDS = ['TIME_BAR', 'SCRIPTED', 'BRAIN'];
const GHOST_T = 'tuple(uint8,uint8,uint256,uint32,uint8,bytes,uint16)';
const TERMS_T = 'tuple(uint8,uint256,uint16)';
const RACECFG_T = 'tuple(bool,uint8,bool,uint8[],uint16,uint32,uint32,uint8,bool,uint8,uint8,bool,uint8,bool,uint8,bool,uint16,int16,bool,uint8,int16,int16,bool,int16,bool,uint8,uint8,uint8,bool,bool,bool,int16,bool,bool)';
/// CampaignLib.trialCfg(maxTicks, 0, 0, mode) as the engine's RaceCfg tuple
/// (the cfg InvertedGhost validates a SCRIPTED ghost under).
function trialCfgTuple(maxTicks, m) {
  const ev = m.winCondition === 2;
  return [false, 0, false, [4], maxTicks, 0, 0, 0, false, 0, 0, false, 0, false, 0, false, 0,
    m.smashReward, !!m.smashTeam, m.winCondition === 1 ? m.carHp : 0, m.hitReward, m.hitPenalty, false,
    m.harvestReward, !!m.harvestTeam, m.ripenTicks, ev ? 2 : 0, ev ? m.winEventClass : 0, ev ? !!m.winEventTeam : false,
    false, !!m.carryEnabled, m.deliverReward, !!m.deliverTeam, false];
}
/// Entry registration (owner ruling 2026-10-03: an entry is a track cohort for
/// beating the IG, with no dailies of its own; its dailies world is the IG).
async function submitEntryWorld(openId, rungs, name) {
  return sendTx('registerEntryWorld', XSEL.wrRegisterEntry, ['uint32', 'uint256[]', 'string'], [openId, rungs, name], WR());
}
async function loadIG() {
  if (!IG()) return null;
  const c = CAMP.comm || await loadCommunity();
  const me = RPC.from;
  CAMP.ig = {};
  // CommunityCampaign.GHOST_WINS_NEEDED (measured 8/8 on 2026-09-28; read, not hard-coded)
  if (CC()) CAMP.ghostWins = Number(await call1(CC(), '4e2fed2f', [], [], 'uint32').catch(() => 8));
  for (const w of c.worlds.filter(x => x.open)) {
    const i = await rcall(IG(), IGSEL.info, ['uint32'], [w.id], ['bool', 'address', 'uint8', 'uint16', 'address', 'uint256big', 'uint16', 'uint256big', 'uint32', 'address', 'uint32', 'uint64']);
    const g = { id: w.id, posted: i[0], poster: i[1], kind: i[2], par: i[3], feeToken: i[4], feeAmount: i[5], ownerFeeBps: i[6], pot: i[7],
      winnerEntry: i[8], winnerPlayer: i[9], winnerRaces: i[10], wonAt: Number(i[11]) };
    g.feeAsset = String(g.feeToken).toLowerCase() === String(RPC.addr.token || '').toLowerCase() ? 1 : 0;
    g.live = g.posted && g.winnerEntry === 0;
    g.entries = c.worlds.filter(x => x.parent === w.id);
    g.enrolled = {}; g.copied = {};
    for (const e of g.entries) {
      g.enrolled[e.id] = await call1(IG(), IGSEL.enrolled, ['uint32'], [e.id], 'bool').catch(() => false);
      g.copied[e.id] = await call1(IG(), IGSEL.copied, ['uint32'], [e.id], 'bool').catch(() => false);
    }
    if (g.kind === 1) { try { const t = await rcall(IG(), IGSEL.ticks, ['uint32'], [w.id], ['uint16', 'uint16']); g.ghostTicks = t[0]; } catch (e) {} }
    if (g.posted) {
      // ghostTrialOf: barTicks != 0 = the TIMED rule (8 solo races, each within barTicks)
      try { const gt = await rcall(IG(), IGSEL.ghostTrialOf, ['uint32'], [w.id], ['bool', 'uint8', 'uint256big', 'uint16']); g.ghostCarId = gt[2]; g.barTicks = gt[3]; } catch (e) {}
      try { const d2 = await rcall(IG(), IGSEL.difficulty, ['uint32'], [w.id], ['uint16', 'uint16', 'uint16']); if (d2[1]) g.diff = { best: d2[0], bps: d2[1], barTicks: d2[2] }; } catch (e) {}
    }
    if (g.kind === 2) { try { const pv = await rcall(IG(), IGSEL.provenance, ['uint32'], [w.id], ['uint8', 'uint32', 'uint8', 'uint256big', 'uint64']); g.prov = { sourceKind: pv[0], world: pv[1], slot: pv[2], carId: pv[3] }; } catch (e) {} }
    const n = await call1(IG(), IGSEL.certCount, ['uint32'], [w.id], 'uint256').catch(() => 0n);
    g.certs = [];
    for (let k = 0; k < Number(n); k++) {
      const x = await rcall(IG(), IGSEL.certAt, ['uint32', 'uint256'], [w.id, k], ['uint32', 'address', 'uint8', 'uint32', 'uint32', 'uint32', 'uint64']);
      g.certs.push({ entry: x[0], player: x[1], slot: x[2], budRaces: x[3], entryRaces: x[4], attempt: x[5], at: Number(x[6]) });
    }
    g.bestBud = await rcall(IG(), IGSEL.fewestRaces, ['uint32'], [w.id], ['bool', 'uint32', 'address', 'uint32']).catch(() => [false]);
    g.bestEntry = await rcall(IG(), IGSEL.fewestEntry, ['uint32'], [w.id], ['bool', 'uint32', 'address', 'uint32']).catch(() => [false]);
    g.owed = await call1(IG(), IGSEL.owed, ['uint32', 'address'], [w.id, me], 'uint256big').catch(() => 0n);
    CAMP.ig[w.id] = g;
  }
  return CAMP.ig;
}
function igGhostLine(g, w) {
  if (!g.posted) return '<span class="rec">no ghost posted yet</span>';
  if (g.diff) return `${g.kind === 1 ? `📜 <b>SCRIPTED</b> (the script's ${g.diff.best}-tick run)` : `⏱ <b>TIME_BAR</b> (the trial's optimal ${g.diff.best} ticks)`}: difficulty <b>×${(g.diff.bps / 10000).toFixed(2)}</b> of the best time: <b>8 solo races</b>, every one within <b>${g.diff.barTicks}</b> ticks`;
  if (g.kind === 0) return `⏱ <b>TIME_BAR</b> (event-count world): meet the bar ${(w.bar / 10).toFixed(1)} over 8 solo races`;
  if (g.kind === 1) return `📜 <b>SCRIPTED</b>: a fixed move script finishing in <b>${g.ghostTicks || '?'}</b> ticks`;
  return `🧠 <b>BRAIN</b> ghost: a frozen clone of the poster's ${g.prov ? ['pet #' + g.prov.carId, `community bud C${g.prov.world}·S${g.prov.slot + 1}`, `campaign bud ${slotName(g.prov.world, g.prov.slot)}`][g.prov.sourceKind] : 'brain'}; win <b>${CAMP.ghostWins || 8}/8</b> no-contact head-to-head races AND meet the bar`;
}
async function renderIGView(body) {
  if (!IG() || !WR()) { body.innerHTML = `<div class="card" style="padding:16px"><div class="rec">InvertedGhost isn't wired on this deployment.</div></div>`; return; }
  body.innerHTML = `<div class="card" style="padding:16px"><div class="rec" style="color:var(--ink-dim)">👻 Summoning the ghosts…</div></div>`;
  await loadCommunity(); await loadIG();
  const c = CAMP.comm, ig = CAMP.ig;
  const opens = c.worlds.filter(w => w.open);
  const cards = opens.map(w => {
    const g = ig[w.id] || {};
    const mine = isMe(w.creator);
    const entries = (g.entries || []).map(e => `<div class="rewardLine"><span>📜 #${e.id} · <b>${esc(e.name)}</b> ·
        curriculum by <b>${isMe(e.creator) ? 'you' : shortAddr(e.creator)}</b> vs <b>${mine ? 'your' : shortAddr(w.creator) + "'s"}</b> ghost · ${e.rungs.length} rungs
        ${g.copied[e.id] ? '<span class="chipTag bad" title="Disqualified: a rung copies content an earlier-published entry owns">⚠ copied</span>' : g.enrolled[e.id] ? '<span class="chipTag ok">enrolled</span>' : '<span class="chipTag">not enrolled</span>'}
        ${g.winnerEntry === e.id ? '<span class="chipTag warn">🏆 winner</span>' : ''}</span>
      <span>${isMe(e.creator) && !g.enrolled[e.id] && g.posted ? `<button class="btn amber small" data-igenroll="${e.id}">Enroll</button>` : ''}
        <button class="btn ghost small" data-igplay="${e.id}">Play →</button></span></div>`).join('');
    const byBud = (g.certs || []).filter(x => !g.copied[x.entry]).slice().sort((a, b) => a.budRaces - b.budRaces).slice(0, 5);
    const entryBest = {};
    for (const x of (g.certs || [])) if (!g.copied[x.entry] && (!entryBest[x.entry] || x.entryRaces < entryBest[x.entry].entryRaces)) entryBest[x.entry] = x;
    const byEntry = Object.values(entryBest).sort((a, b) => a.entryRaces - b.entryRaces).slice(0, 5);
    const lb = (rows, key, lbl) => rows.length ? rows.map((x, k) => `<div class="lbRow ${isMe(x.player) ? 'you' : ''}"><span class="pos">${k + 1}</span>
        <span>${isMe(x.player) ? 'you' : shortAddr(x.player)} · entry #${x.entry}${key === 'budRaces' ? ` · S${x.slot + 1}` : ''}</span><span class="t">${x[key]} ${lbl}</span></div>`).join('')
      : '<div class="rec" style="font-size:12px;color:var(--ink-dim)">No certifications yet: first fresh-lineage bud to certify wins the pot.</div>';
    return `<div class="card" style="padding:14px 16px;margin-bottom:12px;${g.live ? 'border-color:var(--violet)' : ''}">
      <div style="display:flex;gap:12px;align-items:center">
        <div class="bossMedal" style="border-color:var(--violet)">👻</div>
        <div style="flex:1;min-width:0"><b style="font-size:16px">#${w.id} · ${esc(w.name)}</b> ${modeBadge(w.mode)} <span class="chipTag">rules v${w.rules}</span>
          ${g.live ? '<span class="chipTag vio">LIVE</span>' : g.posted ? '<span class="chipTag warn">won</span>' : '<span class="chipTag">awaiting ghost</span>'}
          <div class="rec" style="font-size:12.5px;color:var(--ink-dim);margin-top:3px">posted by <b>${mine ? 'you' : shortAddr(w.creator)}</b> · trial #${w.trial} (par ${g.par || '?'}) · ${igGhostLine(g, w)}</div></div>
        <div class="stat" style="text-align:right"><span class="k">Pot</span><span class="v" style="color:var(--mint)">${g.posted ? fmtAsset(g.feeAsset, g.pot) : '—'}</span>
          <span class="rec" style="font-size:11px;color:var(--ink-dim)">${g.posted ? `bud fee ${fmtAsset(g.feeAsset, g.feeAmount)} · owner ${(g.ownerFeeBps / 100).toFixed(1)}%` : ''}</span></div>
      </div>
      ${g.winnerEntry ? `<div class="sub" style="margin-top:8px">🏆 Won by entry <b>#${g.winnerEntry}</b> (${isMe(g.winnerPlayer) ? 'you' : shortAddr(g.winnerPlayer)}) in <b>${g.winnerRaces}</b> training races. The pot paid 50/50 to the curriculum author and the certifying player; from now on every entry bud pays ${w.dailies && w.dailies.enabled ? 'this challenge daily\'s bud fee (into its pot)' : 'only the poster\'s owner share of the ghost fee'}.</div>` : ''}
      <div class="modalBtns" style="justify-content:flex-start;flex-wrap:wrap;gap:6px;margin-top:10px">
        ${mine && !g.posted ? `<button class="btn mint small" data-igpost="${w.id}">👻 Post the ghost…</button>` : ''}
        ${g.posted && g.live ? `<button class="btn cyan small" data-igentry="${w.id}">📜 Submit an entry curriculum…</button>` : ''}
        ${g.owed > 0n ? `<button class="btn amber small" data-igclaim="${w.id}">💰 Claim ${fmtAsset(g.feeAsset, g.owed)}</button>` : ''}
        ${w.dailies && w.dailies.enabled ? `<button class="btn ghost small" data-igplay="${w.id}" title="The challenge daily: race it with a bud from any entry (pot ${fmtAsset(w.dailies.feeAsset, w.pot)})">🏆 Challenge daily →</button>` : ''}
      </div>
      ${entries ? `<div class="sectionTitle" style="margin:12px 0 4px">Entries</div>${entries}` : ''}
      ${g.posted ? `<div style="display:grid;grid-template-columns:1fr 1fr;gap:12px;margin-top:10px">
        <div class="board" style="padding:0"><h4 title="Fewest training races by the certifying BUD">🏎 Fastest bud (per-bud races)</h4>${lb(byBud, 'budRaces', 'races')}</div>
        <div class="board" style="padding:0"><h4 title="Fewest cumulative training races across the WHOLE entry (all buds, all players)">📜 Leanest curriculum (whole-entry races)</h4>${lb(byEntry, 'entryRaces', 'races')}</div>
      </div>` : ''}
    </div>`;
  }).join('');
  body.innerHTML = `
    <div class="sub" style="border-left:3px solid var(--violet);padding-left:10px;margin-bottom:10px;font-size:13px;color:var(--ink-dim);line-height:1.5">
      👻 <b style="color:var(--ink)">Inverted Ghost.</b> Post a boss (the trial + a ghost), and players compete on <b>curriculum design</b>: each entry is a set of rungs
      that raise buds to beat your ghost. Entries are track cohorts with <b>no dailies of their own</b>: every bud into any entry pays your fee (your owner share + the winner pot; after the win, your challenge daily). The first <b>fresh-lineage</b> bud of an enrolled entry to certify wins the pot,
      split 50/50 between the curriculum's author and the player. No deadline. Entry authors can arm the <b>🎓 probe-gated curriculum</b> (the campaign's anti-overtraining rules) on their entry.</div>
    <div class="modalBtns" style="justify-content:flex-start;margin:0 0 12px"><button class="btn mint small" id="igNew">＋ Open a world for a ghost (trial only)</button></div>
    ${cards || `<div class="card" style="padding:16px"><div class="rec">No open-curriculum worlds yet.</div></div>`}`;
  $('igNew').onclick = () => openRegisterWorld({ open: true });
  body.querySelectorAll('[data-igpost]').forEach(b => b.onclick = () => openPostChallenge(Number(b.dataset.igpost)));
  body.querySelectorAll('[data-igentry]').forEach(b => b.onclick = () => openSubmitEntry(Number(b.dataset.igentry)));
  body.querySelectorAll('[data-igenroll]').forEach(b => b.onclick = async () => {
    b.disabled = true;
    try { await sendTx('enroll', IGSEL.enroll, ['uint32'], [Number(b.dataset.igenroll)], IG()); SND.chime(); toast('📜 Entry enrolled: its fresh-lineage buds can now win the pot.'); await renderIGView(body); }
    catch (e) { b.disabled = false; }
  });
  body.querySelectorAll('[data-igplay]').forEach(b => b.onclick = () => { CAMP.csel = Number(b.dataset.igplay); CAMP.view = 'community'; renderWorldsBody(); });
  body.querySelectorAll('[data-igclaim]').forEach(b => b.onclick = async () => {
    b.disabled = true;
    try { await sendTx('claim', IGSEL.claim, ['uint32'], [Number(b.dataset.igclaim)], IG()); SND.fanfare(); toast('💰 Winnings claimed.'); await refreshPet().catch(() => {}); renderPetPanel(); await renderIGView(body); }
    catch (e) { b.disabled = false; }
  });
}

// ---- entry curriculum submission (+ the probe gate, owner rulings 2026-10-03) ----
async function openSubmitEntry(openId) {
  const c = CAMP.comm, w = c.worlds.find(x => x.id === openId);
  const tracks = c.tracks.filter(t => t.trackId !== w.trial);
  showModal(`<h2>📜 Submit a curriculum vs #${openId}</h2>
    <div class="sub">Your entry is an ordinary world whose trial is <b>${esc(w.name)}</b>'s ghost. Build its rungs in order from the <b>built-in track families</b>
      (recommended: the gate probes them on fresh draws) and/or your own Workshop tracks (never the trial). Copying a Workshop rung another entry published first gets you disqualified; family draws are public.</div>
    <div class="formGrid"><label class="full">Entry name<input id="seName" maxlength="40" value="My Curriculum"></label></div>
    ${rungBuilderHtml('se', tracks)}
    <div class="rec" style="font-size:11.5px;color:var(--ink-dim);margin-top:6px">📅 Entries have <b>no dailies of their own</b>: every bud into your entry pays the ghost's terms (the winner pot while it is live; afterwards the IG world's challenge daily). Your reward is the pot's author half if your curriculum raises the winner.</div>
    <div class="modalBtns"><button class="btn ghost" id="mCancel">Cancel</button><button class="btn mint" id="mSub" style="flex:2">Submit &amp; enroll</button></div>`);
  $('mCancel').onclick = closeModal;
  const rb = bindRungBuilder('se', tracks);
  $('mSub').onclick = async () => {
    if (!rb.items.length) { toast('Add at least one rung.'); return; }
    $('mSub').disabled = true;
    try {
      const rungs = await materializeRungs(rb.items);
      await submitEntryWorld(openId, rungs, $('seName').value.trim() || 'Entry');
      const n = await call1(WR(), XSEL.wrCount, [], [], 'uint32');
      try { await sendTx('enroll', IGSEL.enroll, ['uint32'], [n], IG()); } catch (e) {}
      await armGate(n, rb.items, rb.gate());
      SND.fanfare(); closeModal(); toast(`📜 Entry #${n} submitted and enrolled${rb.gate() ? ' with the probe-gated curriculum' : ''}.`);
      await renderIGView($('worldsBody'));
    } catch (e) { $('mSub').disabled = false; }
  };
}

// ---- post the ghost ----
let ENGINE_LOAD = null;
/// The on-chain build does not ship the JS engine; the SCRIPTED preview lazily
/// loads the demo's byte-exact port (ENGINE.chain) from ../demo/engine.js.
function ensureEngine() {
  if (typeof ENGINE !== 'undefined' && ENGINE.chain) return Promise.resolve(true);
  if (!ENGINE_LOAD) ENGINE_LOAD = new Promise((res) => {
    const sc = document.createElement('script');
    sc.src = '../demo/engine.js'; sc.onload = () => res(typeof ENGINE !== 'undefined'); sc.onerror = () => res(false);
    document.head.appendChild(sc);
  });
  return ENGINE_LOAD;
}
const MOVE_KEYS = { U: 0, D: 1, L: 2, R: 3, '↑': 0, '↓': 1, '←': 2, '→': 3 };
const MOVE_GLYPH = ['↑', '↓', '←', '→', 'f↑', 'f↓', 'f←', 'f→', 'J', 'X'];
/// "RRDDLLU 3 0 | 1 2" -> bytes: moves (U/D/L/R or digits 0-9), then 0xFF +
/// the per-round duel stream after "|".
function parseScript(txt) {
  const [mv, duel] = String(txt || '').split('|');
  const out = [];
  for (const ch of mv.replace(/\s+/g, '')) {
    if (MOVE_KEYS[ch.toUpperCase()] !== undefined) out.push(MOVE_KEYS[ch.toUpperCase()]);
    else if (/[0-9]/.test(ch)) out.push(Number(ch));
  }
  if (duel !== undefined) { out.push(0xFF); for (const tok of duel.trim().split(/[\s,]+/).filter(Boolean)) out.push(Number(tok) & 0xFF); }
  return out;
}
function tileRaw(track) { const b = []; for (let y = 0; y < track.h; y++) for (let x = 0; x < track.w; x++) b.push(track.grid[y][x].rbyte); return b; }
/// A good starting script: greedy descent of the track's BFS progress.
function greedyScript(track) {
  const D = [[0, -1], [0, 1], [-1, 0], [1, 0]];
  let x = null, y = null;
  for (let yy = 0; yy < track.h && x === null; yy++) for (let xx = 0; xx < track.w; xx++) if (track.grid[yy][xx].start) { x = xx; y = yy; break; }
  const out = [];
  for (let k = 0; k < 100 && x !== null; k++) {
    let best = -1, bv = -1;
    for (let a = 0; a < 4; a++) { const nx = x + D[a][0], ny = y + D[a][1]; if (nx < 0 || ny < 0 || nx >= track.w || ny >= track.h || track.grid[ny][nx].wall) continue; const p = track.grid[ny][nx].progress; if (p > bv) { bv = p; best = a; } }
    if (best < 0) break;
    out.push(best); x += D[best][0]; y += D[best][1];
    if (track.grid[y][x].finish) break;
  }
  return out.map(a => 'UDLR'[a]).join('');
}
/// Post the ghost: InvertedGhost.postChallenge(openWorldId, GhostSpec, Terms).
/// GhostSpec's trailing multipleBps is the difficulty of a TIMED ghost
/// (TIME_BAR / SCRIPTED on a racing world: every race within ceil(best x
/// multiple)); 0 for BRAIN and EVENT_COUNT worlds (they keep the registered bar).
async function postGhostChallenge(openId, spec, terms, multipleBps) {
  return sendTx('postChallenge', IGSEL.post, ['uint32', GHOST_T, TERMS_T], [openId, spec.concat([multipleBps || 0]), terms], IG());
}
/// CampaignLib.optimalTicks of a track (TIME_BAR's best time), via the
/// byte-exact port in demo/engine.js (loaded lazily on the chain build).
async function optimalTicksOf(track) {
  if (!await ensureEngine() || !ENGINE.optimalTicks) return 0;
  const st = [];
  for (let y = 0; y < track.h; y++) for (let x = 0; x < track.w; x++) if (track.grid[y][x].start && !track.grid[y][x].wall) st.push(x, y);
  const t = ENGINE.optimalTicks(track.w, track.h, rawTilesOf(track), st);
  return t >= 0xFFFF ? 0 : t;
}
/// The open world's CHALLENGE daily (fixed at registration, 2026-09-29), shown
/// where the ghost is posted: which ghost kind makes it head-to-head.
function challengeDailySummary(w, kind) {
  const d = w.dailies;
  if (!d || !d.enabled) return `<div class="rec" style="font-size:12px;color:var(--ink-dim);margin-top:10px">📅 No challenge daily: this world was registered without one (dailies are fixed at creation).</div>`;
  const vs = d.ghostKind === 1 ? (kind === 2 ? 'head-to-head vs <b>this BRAIN ghost</b>' : 'SOLO (a TIME_BAR / SCRIPTED ghost has no car to race a new maze each day)')
    : d.ghostKind === 2 ? 'vs your snapshot ghost' : 'solo';
  return `<div class="card" style="padding:10px 12px;margin-top:10px;background:var(--card2)"><div class="rec" style="font-size:12px">🏆 <b>Challenge daily</b> (fixed at registration): a fresh maze each day (${mazeLine(d.maze)}), ${vs};
    any entry's bud may race it once a day, paid from the challenge daily pot (deposits only)${optionsLine(d)}. Bud fees fund the winner pot while the ghost is live, never the daily.</div></div>`;
}
async function openPostChallenge(openId) {
  const c = CAMP.comm || await loadCommunity();
  const w = c.worlds.find(x => x.id === openId);
  const track = await chGetTrack(w.trial);
  const par = track.fastest || 0;
  let maxSpeed = 1; for (const row of track.grid) for (const cell of row) if (!cell.wall && cell.speed > maxSpeed && !cell.hurdle && !cell.crate) maxSpeed = cell.speed;
  const ev = w.mode.winCondition === 2;
  // CampaignLib.barSane (racing): dnf > par, bar < dnf*10, bar*maxSpeed >= par*10
  const sane = ev ? w.bar > 0 : (w.dnf > par && w.bar < w.dnf * 10 && w.bar * maxSpeed >= par * 10);
  const ratio = par ? w.bar / (par * 10) : 0;
  const band = ev ? 'event-count bar' : difficultyBand(ratio);
  const best = ev ? 0 : await optimalTicksOf(track);   // TIME_BAR's best time (CampaignLib.optimalTicks)
  const budget = w.maxTicks || 100;
  let scriptTicks = 0;                                   // SCRIPTED's best time (its validated finish)
  const d = CAMP.data || { pets: [], petNames: {} };
  const sources = d.pets.map(id => ({ k: 0, id, label: `🐾 ${d.petNames[id] || 'Pet #' + id}` }))
    .concat((CAMP.comm.worlds || []).flatMap(x => x.buds.filter(b => b.exists).map(b => ({ k: 1, world: x.id, slot: b.slot, label: `🌱 community C${x.id}·S${b.slot + 1}${b.certified ? ' ⭐' : ''}` }))))
    .concat((CAMP.data ? CAMP.data.worlds : []).flatMap(x => x.buds.filter(b => b.exists).map(b => ({ k: 2, world: x.id, slot: b.slot, label: `🌳 campaign ${slotName(x.id, b.slot)}${b.certified ? ' ⭐' : ''}` }))));
  let kind = 0;
  const draw = () => {
    showModal(`<h2>👻 Post the ghost of #${openId}</h2>
      <div class="sub">Trial track #${w.trial} · par <b>${par}</b> · bar ${(w.bar / 10).toFixed(1)} · DNF ${w.dnf}. The ghost is immutable once posted.</div>
      <div class="wNav" style="margin-top:10px">${GHOST_KINDS.map((k, i) => `<button class="tool ${i === kind ? 'on' : ''}" data-gk="${i}">${['⏱ TIME_BAR', '📜 SCRIPTED', '🧠 BRAIN'][i]}</button>`).join('')}</div>
      <div id="gkBody"></div>
      ${!ev && kind !== 2 ? `<div class="formGrid"><label class="full" title="GhostSpec.multipleBps: every one of the 8 Trial races must finish within ceil(best time × this) ticks (≥ 1.00, bar inside the ${budget}-tick budget)">Difficulty (× the ${kind === 1 ? "script's" : "trial's optimal"} time)<input id="pcMult" value="1.35"></label></div>
        <div class="card" style="padding:10px 12px;margin-top:6px;background:var(--card2)" id="pcTimed"></div>` : ''}
      <div class="sectionTitle" style="margin:14px 0 4px">Terms</div>
      <div class="formGrid">
        <label>Fee asset<select id="pcAsset"><option value="1">BYTES</option><option value="0">CDT</option></select></label>
        <label title="Charged on every bud into an enrolled entry while the ghost is live (0 = free IG)">Bud fee<input id="pcFee" value="5"></label>
        <label title="Your share of every bud fee (pull-claimed), 0-100%; the rest funds the pot">Owner fee %<input id="pcOwner" value="20"></label>
      </div>
      ${challengeDailySummary(w, kind)}
      <div class="modalBtns"><button class="btn ghost" id="mCancel">Cancel</button><button class="btn mint" id="mPost" style="flex:2">Post the ghost</button></div>`);
    document.querySelectorAll('[data-gk]').forEach(b => b.onclick = () => { kind = Number(b.dataset.gk); draw(); });
    $('mCancel').onclick = closeModal;
    const gb = $('gkBody');
    // the registered bar + its sanity band bind only UNTIMED ghosts (BRAIN, or any kind on an EVENT_COUNT world)
    const barPanel = `<div class="card" style="padding:12px;margin-top:8px;background:var(--card2)">
        <div class="rewardLine"><span>Registered bar ÷ best time</span><b>${(w.bar / 10).toFixed(1)} / ${par} = ×${ratio.toFixed(2)}</b></div>
        <div class="rewardLine"><span>Difficulty band</span><b>${band}</b></div>
        <div class="rewardLine"><span title="CampaignLib.barSane: not trivially passable by an all-DNF car, not physically impossible">On-chain sanity band</span><b style="color:${sane ? 'var(--mint)' : 'var(--coral)'}">${sane ? '✓ passes' : '✗ InsaneBar: posting will revert'}</b></div>
        <div class="rec" style="font-size:12px;color:var(--ink-dim);margin-top:6px">Guidance (owner ruling): bars sit at the <b>strict edge</b> of the measured gap. Calibrate with <code>test/CalibrateTrialSim.t.sol</code>;
          a lenient bar is ground out by free retries. The bar was fixed when the world was registered.</div></div>`;
    if (kind === 0) {
      gb.innerHTML = ev ? barPanel : `<div class="rec" style="font-size:12px;color:var(--ink-dim);margin-top:8px">⏱ The ghost is a <b>time</b>: the trial's time-optimal finish from its slowest start (CampaignLib.optimalTicks = <b>${best || '?'}</b> ticks) × your multiple. A bud certifies iff <b>every one of 8 solo races</b> finishes within that bar: exactly "beat a no-contact ghost of that time 8/8".</div>`;
    } else if (kind === 2) {
      gb.innerHTML = `<div class="formGrid"><label class="full">Clone the brain of<select id="pcSrc">${sources.map((s2, i) => `<option value="${i}">${esc(s2.label)}</option>`).join('')}</select></label></div>
        <div class="rec" style="font-size:12px;color:var(--ink-dim);margin-top:6px">A frozen exact copy (with its inherited duel brains) is raced head-to-head with no contact: a bud must win <b>${CAMP.ghostWins || 8} of 8</b> AND meet the registered bar. The source brain is never touched.</div>${barPanel}`;
    } else {
      gb.innerHTML = `<div class="rec" style="font-size:12px;color:var(--ink-dim);margin:8px 0 4px">Moves, one per tick (≤100): <b>U D L R</b> or action digits 0-9 (4-7 strafe-fire, 8 jump, 9 dodge). Optional <b>| duel stream</b> (per-round choices).</div>
        <textarea id="pcScript" class="scriptBox">${greedyScript(track)}</textarea>
        <div style="display:flex;gap:6px;flex-wrap:wrap;margin-top:6px">${['U', 'D', 'L', 'R'].map(k => `<button class="tool" data-mv="${k}">${'↑↓←→'['UDLR'.indexOf(k)]}</button>`).join('')}
          <button class="tool" data-mv="BS">⌫</button><button class="tool" id="pcGreedy">✨ greedy path</button><button class="tool" id="pcClear">clear</button>
          <button class="tool on" id="pcPreview">▶ preview</button></div>
        <div id="pcVerdict" class="verdict" style="padding:8px 0"></div>
        <canvas id="pcCanvas" style="display:block;margin:6px auto 0;max-width:100%;border-radius:8px"></canvas>`;
      const box = $('pcScript');
      gb.querySelectorAll('[data-mv]').forEach(b => b.onclick = () => { box.value = b.dataset.mv === 'BS' ? box.value.replace(/\S\s*$/, '') : box.value + b.dataset.mv; previewScript(w, track); });
      $('pcGreedy').onclick = () => { box.value = greedyScript(track); previewScript(w, track); };
      $('pcClear').onclick = () => { box.value = ''; previewScript(w, track); };
      $('pcPreview').onclick = () => previewScript(w, track, true);
      box.oninput = () => { clearTimeout(box._t); box._t = setTimeout(() => previewScript(w, track), 350); };
      previewScript(w, track, true);
    }
    const timed = () => {
      const host = $('pcTimed'); if (!host) return;
      const mult = Number($('pcMult').value) || 0, bps = Math.round(mult * 10000);
      const b0 = kind === 1 ? (previewScript.lastTicks || 0) : best;
      const bar = b0 ? Math.floor((b0 * bps + 9999) / 10000) : 0;
      const bad = bps < 10000 ? 'below 1.00× the best time can never be met' : bar >= budget ? `bar ≥ the ${budget}-tick budget is no time requirement` : '';
      host.innerHTML = `<div class="rewardLine"><span>Best time</span><b>${b0 ? `${b0} ticks` : kind === 1 ? 'preview the script first' : '?'}${kind === 0 && b0 ? ` (BFS par ${par})` : ''}</b></div>
        <div class="rewardLine"><span>Per-race time bar = ceil(best × ${mult.toFixed(2)})</span><b>${bar || '—'} ticks</b></div>
        <div class="rewardLine"><span>Rule</span><b>8 solo races, every one ≤ ${bar || '?'} ticks</b></div>
        <div class="rewardLine"><span title="InvertedGhost._setMultiple: multiple ≥ 1.00× and the bar strictly inside the tick budget">On-chain check</span><b style="color:${bad ? 'var(--coral)' : 'var(--mint)'}">${bad ? `✗ InsaneMultiple: ${bad}` : '✓ sane multiple'}</b></div>
        <div class="rec" style="font-size:11.5px;color:var(--ink-dim)">${difficultyBand(mult)} · pick the multiple from the calibration sim's bands.</div>`;
    };
    if ($('pcMult')) { $('pcMult').oninput = timed; timed(); previewScript.onTicks = timed; }
    $('mPost').onclick = async () => {
      const asset = Number($('pcAsset').value);
      const terms = [asset, toUnits(asset, $('pcFee').value), Math.round(Number($('pcOwner').value) * 100)];
      let spec;
      if (kind === 0) spec = [0, 0, 0n, 0, 0, new Uint8Array(0)];
      else if (kind === 2) { const s2 = sources[Number($('pcSrc').value)]; if (!s2) { toast('No brain to clone.'); return; } spec = [2, s2.k, BigInt(s2.id || 0), s2.world || 0, s2.slot || 0, new Uint8Array(0)]; }
      else spec = [1, 0, 0n, 0, 0, Uint8Array.from(parseScript($('pcScript').value))];
      $('mPost').disabled = true;
      try {
        await postGhostChallenge(openId, spec, terms, kind !== 2 && !ev && $('pcMult') ? Math.round(Number($('pcMult').value) * 10000) : 0);
        SND.fanfare(); closeModal(); toast('👻 The ghost is posted. Curricula may now enter.');
        CAMP.view = 'ig'; await renderWorldsBody();
      } catch (e) { $('mPost').disabled = false; }
    };
  };
  draw();
}
/// SCRIPTED preview: the script raced ALONE on the trial track by ENGINE.chain
/// (the byte-exact engine port; demo: native, on chain: lazily loaded) with the
/// path drawn over the track, plus the AUTHORITATIVE verdict — the chain's own
/// engine.validateScript (eth_call) on the on-chain build.
async function previewScript(w, track, force) {
  const bytes = parseScript($('pcScript') ? $('pcScript').value : '');
  const v = $('pcVerdict'); if (!v) return;
  if (!bytes.length) { v.innerHTML = '<span class="bad">Empty script.</span>'; return; }
  const modeCfg = trialCfgTuple(w.maxTicks, w.mode);
  let chainV = null;
  if (RPC.abi) {
    try { chainV = await RPC.call(ENGINE_A(), IGSEL.validateScript, ['uint256', 'bytes', RACECFG_T], [w.trial, Uint8Array.from(bytes), modeCfg], ['bool', 'bool', 'uint16', 'uint16']); }
    catch (e) { chainV = null; }
  }
  let js = null;
  if (await ensureEngine()) {
    const C = ENGINE.chain;
    if (!previewScript.E) previewScript.E = C.createEngine();
    const E2 = previewScript.E;
    const tid = E2.addTrack(track.w, track.h, tileRaw(track));
    js = E2.validateScript(tid, bytes, C.applyMode({ raceEps: [4], maxTicks: w.maxTicks }, w.mode));
  } else if (!RPC.abi && RPC.call) {
    js = null;
  }
  const r = chainV ? { legal: chainV[0], finishes: chainV[1], finishTicks: chainV[2], illegalAt: chainV[3] } : js;
  if (!r) { v.innerHTML = '<span class="bad">Preview engine unavailable.</span>'; return; }
  previewScript.lastTicks = r.legal && r.finishes ? r.finishTicks : 0;
  if (previewScript.onTicks) previewScript.onTicks();
  const moves = bytes.indexOf(0xFF) < 0 ? bytes.length : bytes.indexOf(0xFF);
  v.innerHTML = `<div class="row"><span>validateScript ${chainV ? '(on-chain engine)' : '(ENGINE.chain)'}</span><span class="${r.legal ? 'ok' : 'bad'}">${r.legal ? '✓ legal' : `✗ illegal at tick ${r.illegalAt || '?'}${moves > 100 ? ' (over 100 moves)' : ''}`}</span></div>
    <div class="row"><span>Finishes</span><span class="${r.finishes ? 'ok' : 'bad'}">${r.finishes ? `✓ in ${r.finishTicks} ticks (par ${track.fastest})` : '✗ never reaches the finish (ScriptNoFinish)'}</span></div>
    ${r.finishes ? `<div class="row"><span>Best time (the multiple applies to it)</span><span>${r.finishTicks} ticks</span></div>` : ''}
    <div class="row"><span>Moves</span><span>${moves}${bytes.length > moves + 1 ? ` + ${bytes.length - moves - 1} duel choices` : ''}</span></div>
    ${chainV && js && (js.legal !== chainV[0] || js.finishes !== chainV[1] || js.finishTicks !== chainV[2]) ? '<div class="row"><span class="bad">ENGINE.chain preview disagrees with the chain; trust the chain verdict.</span></div>' : ''}`;
  // draw the path
  const cv = $('pcCanvas'); if (!cv || !js) return;
  const ts = Math.max(8, Math.min(Math.floor(440 / track.w), Math.floor(300 / track.h), 26));
  cv.width = track.w * ts; cv.height = track.h * ts;
  const cx = cv.getContext('2d');
  for (let y = 0; y < track.h; y++) for (let x = 0; x < track.w; x++) {
    const c2 = track.grid[y][x];
    cx.fillStyle = c2.wall ? '#0b1020' : c2.finish ? '#4ef0b2' : c2.start ? '#59d5ff' : c2.sticky ? '#7a5c2e' : c2.speed > 1 ? '#6b5a1f' : '#2a3768';
    cx.fillRect(x * ts, y * ts, ts - 1, ts - 1);
  }
  const pbp = js.replay.pbp, n = js.replay.numCars;
  cx.strokeStyle = r.legal && r.finishes ? '#ffc94d' : '#ff6b7a'; cx.lineWidth = Math.max(2, ts / 5); cx.lineJoin = 'round';
  cx.beginPath();
  for (let t = 0; t * 3 * n < pbp.length; t++) {
    const px = pbp[t * 3 * n] * ts + ts / 2, py = pbp[t * 3 * n + 1] * ts + ts / 2;
    if (t === 0) cx.moveTo(px, py); else cx.lineTo(px, py);
  }
  cx.stroke();
  if (r.illegalAt) {
    const t = r.illegalAt;
    if (t * 3 * n < pbp.length) { cx.fillStyle = '#ff6b7a'; cx.beginPath(); cx.arc(pbp[t * 3 * n] * ts + ts / 2, pbp[t * 3 * n + 1] * ts + ts / 2, ts / 2.5, 0, 6.283); cx.fill(); }
  }
}

// ---- entry ghost trials (CommunityCampaign commit/settle) ----
async function commGhostTrial(w, slot, btn) {
  btn.disabled = true;
  try { await sendTx('commitGhostTrial', XSEL.ccCommitGhost, ['uint32', 'uint8'], [w.id, slot], CC()); }
  catch (e) { btn.disabled = false; return; }
  toast('👻 Ghost trial committed: the seed locks in 4 blocks…', 2000);
  await commSettleGhost(w, slot, btn);
}
async function commSettleGhost(w, slot, btn) {
  if (btn) btn.disabled = true;
  for (let k = 0; k < 3; k++) {
    const dd = await rcall(CC(), XSEL.ccBudDetail, ['address', 'uint32', 'uint8'], [RPC.from, w.id, slot], ['bool', 'bool', 'uint64', 'uint256', 'uint32']);
    if (!dd[0]) break;
    await waitPastBlock(Number(dd[2]));
    let rec;
    try { rec = await sendTx('settleGhostTrial', XSEL.ccSettleGhost, ['address', 'uint32', 'uint8'], [RPC.from, w.id, slot], CC()); }
    catch (e) { if (btn) btn.disabled = false; return; }
    if (receiptLogs(rec, XTOPIC.ghostTrialRearmed).length) continue;
    const lg = receiptLogs(rec, XTOPIC.ghostTrial)[0];
    const a = lg ? logArgs(lg, ['uint8', 'uint32', 'uint32', 'uint32', 'bool']) : [slot, 0, 0, 0, false];
    const wins = Number(a[2]), mean = Number(a[3]), cert = !!a[4];
    const g = CAMP.ig && CAMP.ig[w.parent];
    const h2h = g && g.kind === 2, timed = g && g.barTicks > 0;
    if (cert) SND.fanfare(); else SND.sad();
    CAMP.clast = { replay: true, track: w.trial, slot, ghostName: h2h ? '👻 Brain ghost' : undefined,
      text: `👻 Ghost trial: ${timed ? `<b>${wins}/8</b> races within ${g.barTicks} ticks (need all 8)` : `${h2h ? `<b>${wins}/8</b> head-to-head wins (need ${CAMP.ghostWins || 8}) · ` : ''}mean ${(mean / 10).toFixed(1)} vs bar ${(w.bar / 10).toFixed(1)}`} → ${cert ? '<b style="color:var(--amber)">⭐ CERTIFIED</b>' : '<b style="color:var(--coral)">not yet</b>'}` };
    if (cert) { try { await loadIG(); } catch (e) {} }
    await renderCommunityView($('worldsBody'));
    return;
  }
  if (btn) btn.disabled = false;
}
window.renderIGView = renderIGView;

// ============================================================ Brackets (WagerEscrow)
// Single-elimination brackets of 2-8 entrants (owner ruling 2026-09-28). The
// creator picks the content, the per-entry BYTES stake, the cranker TIP (bps of
// the pot per settled match; tipBps x maxMatches <= 2%) and the REFUND window
// (1-90 days). Entering burns the stake and freezes the fielded brain into a
// per-entry clone. Each round is seeded by a future block; ANYONE may settle a
// match (and earns the tip). Past the refund window anyone may refund an
// unsettled bracket. Paid places: n>=7 top 3 (3rd-place match), 5-6 top 2,
// 2-4 winner-take-all. A tied match is decided by a bo3 duel of the clones.
const BSEL = {
  create: 'f7097742', enter: '086fce8c', start: '651ea943', settle: 'a09d0dce', refund: 'f491dbf7', cancel: '32432233',
  count: '6e2b2c7c', get: '1a5bd7fc', bracket: '3c85788e', matches: 'e60d585a', entrant: 'fb5ae96a',
  entrantCount: 'a8023c5a', refundAt: 'bb7ec3d6', content: '82f837ba', entered: '453548a5', rake: '21c9c44a',
  bytesTransfer: 'a9059cbb',
};
const BTOPIC = {
  matchSettled: '0xb4da1bac7eac4cfb464a203d299e36475f0cc053bffb7b823dd6fea0875127c2', // MatchSettled(uint256 indexed,uint8,uint8,uint8,uint8,address,uint256)
  tourSettled: '0xdd02c50dda3844dae7cd0f5f3776f066ce48aa6f2c0223fe156dcca86f67eb9f',  // TourSettled(uint256 indexed,uint8,uint256,uint256)
};
const CONTENT_T = 'tuple(uint256,uint32,uint16,uint8,int16,int16,int16,int16,uint8,uint8,uint8,uint8,bool,bool,bool,uint8)';
const MATCH_T = 'tuple(uint8,uint8,uint8,bool,bool)[]';
const BRACKET_T = 'tuple(uint8,uint8,uint8,uint16,uint256,uint8[3])';
const WE = () => RPC.addr.wagerEscrow;
const TOUR_STATUS = ['—', 'Open', 'In progress', 'Settled', 'Refunded'];
const TOUR_CHIP = ['', 'ok', 'cy', 'warn', 'bad'];
const paidPlacesN = (n) => (n >= 7 ? 3 : n >= 5 ? 2 : 1);
const maxMatchesN = (n) => n - 1 + (n >= 7 ? 1 : 0);
const BOT_CARS = [0x57A00001, 0x57A00002, 0x57A00003];   // the Genesis starter lines' certified founder brains (labels only)
CAMP.bsel = null;
// FieldGate refs (src/FieldGate.sol, audit fix 2026-10-03): the escrow fields
// only what the CALLER owns — a pet by its tokenId (it must be HEALTHY), or a
// bud named (source, world, slot) and resolved against the caller's address.
const FIELD_WC = 1n, FIELD_CC = 2n;
const budRef = (src, w, slot) => (src << 248n) | (BigInt(w) << 8n) | BigInt(slot);

/// The bracket's Content (WagerEscrow.Content) from a world's ModeSpec: the ONE
/// place its shape is assembled. worldId is a WorldRegistry id (0 = none: the
/// owner campaign worlds live in WorldCampaign, so they race as plain content).
function bracketContent(trackId, worldId, maxTicks, m) {
  const ev = m.winCondition === 2;
  return [BigInt(trackId), worldId, maxTicks, m.winCondition === 1 ? m.carHp : 0, m.smashReward, m.hitReward, m.hitPenalty,
    m.harvestReward, m.ripenTicks, ev ? 2 : 0, ev ? m.winEventClass : 0, 0, !!m.smashTeam, !!m.harvestTeam, !!m.winEventTeam, 0];
}
/// Content a bracket can race. WagerEscrow.Content carries no carry/tile-class
/// fields, so CARRY worlds (W5) and plot worlds (W6) are not expressible yet.
function bracketContentOptions() {
  const out = [];
  for (const w of (CAMP.data ? CAMP.data.worlds : [])) {
    if (w.mode.carryEnabled || (w.mode.tileClasses && w.mode.tileClasses.length) || w.mode.winCondition === 2) continue;
    [w.trial].concat(w.rungs).forEach((t, i) => out.push({ label: `${wName(w.id)} · ${i === 0 ? 'Trial track' : 'R' + i} (#${t})`, content: bracketContent(t, 0, w.maxTicks, w.mode) }));
  }
  for (const w of (CAMP.comm ? CAMP.comm.worlds : [])) {
    if (w.mode.carryEnabled || w.mode.winCondition === 2) continue;
    out.push({ label: `🪐 #${w.id} ${w.name} · trial (#${w.trial}) · rake to its creators`, content: bracketContent(w.trial, w.id, w.maxTicks, w.mode) });
  }
  return out;
}
/// Cars I can field: my pets (HEALTHY only, checked on chain), my campaign
/// buds, my community buds. `car` = the engine brain (labels), `ref` = what the
/// escrow takes (FieldGate ref).
function myFieldableCars() {
  const d = CAMP.data || { pets: [], petNames: {}, worlds: [] };
  const cars = d.pets.map(id => ({ car: BigInt(id), ref: BigInt(id), label: `🐾 ${d.petNames[id] || 'Pet #' + id} (must be HEALTHY)` }));
  for (const w of d.worlds) for (const b of w.buds) if (b.exists) cars.push({ car: BigInt(b.carId), ref: budRef(FIELD_WC, w.id, b.slot), label: `🌳 ${slotName(w.id, b.slot)}${b.certified ? ' ⭐' : ''}` });
  for (const w of (CAMP.comm ? CAMP.comm.worlds : [])) for (const b of w.buds) if (b.exists) cars.push({ car: BigInt(b.carId), ref: budRef(FIELD_CC, w.id, b.slot), label: `🌱 C${w.id}·S${b.slot + 1}${b.certified ? ' ⭐' : ''}` });
  return cars;
}
function carLabel(car, player) {
  const k = BigInt(car).toString();
  const mine = myFieldableCars().find(c => c.car.toString() === k);
  if (mine) return mine.label;
  const bi = BOT_CARS.indexOf(Number(car));
  if (bi >= 0) return ['⭐ Ladder star', '⭐ Ring star', '⭐ Balanced star'][bi];
  return `car ${shortId(car)}`;
}
async function loadBrackets() {
  const me = RPC.from;
  const n = Number(await call1(WE(), BSEL.count, [], [], 'uint256'));
  const ids = []; for (let i = n - 1; i >= 0 && ids.length < 12; i--) ids.push(i);
  const tours = [];
  for (const id of ids) {
    const g = await rcall(WE(), BSEL.get, ['uint256'], [id], ['address', 'uint256big', 'uint8', 'uint8', 'uint8', 'uint64', 'address', 'address']);
    const t = { id, creator: g[0], stake: g[1], max: g[2], n: g[3], status: g[4], targetBlock: Number(g[5]), worldCreator: g[6], trackCreator: g[7] };
    const [br] = await rcall(WE(), BSEL.bracket, ['uint256'], [id], [BRACKET_T]);
    Object.assign(t, { round: br[0], left: br[1], bye: br[2], tipBps: br[3], tipsPaid: BigInt(br[4]), places: Array.from(br[5]).map(Number) });
    t.refundAt = Number(await call1(WE(), BSEL.refundAt, ['uint256'], [id], 'uint64'));
    const [ct] = await rcall(WE(), BSEL.content, ['uint256'], [id], [CONTENT_T]);
    t.content = ct;
    t.entrants = [];
    for (let i = 0; i < t.n; i++) {
      const e = await rcall(WE(), BSEL.entrant, ['uint256', 'uint256'], [id, i], ['address', 'uint256big', 'uint256big']);
      t.entrants.push({ idx: i, player: e[0], car: e[1], frozen: e[2] });
    }
    t.entered = await call1(WE(), BSEL.entered, ['uint256', 'address'], [id, me], 'bool').catch(() => false);
    t.matches = t.status === 2 ? (await rcall(WE(), BSEL.matches, ['uint256'], [id], [MATCH_T]))[0].map((m, k) => ({ k, a: m[0], b: m[1], winner: m[2], done: m[3], third: m[4] })) : [];
    t.history = (await getLogs(WE(), [BTOPIC.matchSettled, topicNum(id)])).map(lg => {
      const a = logArgs(lg, ['uint8', 'uint8', 'uint8', 'uint8', 'address', 'uint256']);
      return { round: Number(a[0]), k: Number(a[1]), winner: Number(a[2]), loser: Number(a[3]), cranker: a[4], tip: BigInt(a[5]) };
    });
    const st = (await getLogs(WE(), [BTOPIC.tourSettled, topicNum(id)]))[0];
    if (st) { const a = logArgs(st, ['uint8', 'uint256', 'uint256']); t.pot = BigInt(a[1]); t.rake = BigInt(a[2]); }
    tours.push(t);
  }
  const rake = await call1(WE(), BSEL.rake, [], [], 'uint16').catch(() => 300);
  CAMP.br = { tours, rake };
  return CAMP.br;
}
const entrantName = (t, i) => {
  const e = t.entrants[i]; if (!e) return '?';
  return `${isMe(e.player) ? '<b style="color:var(--mint)">you</b>' : shortAddr(e.player)} · ${esc(carLabel(e.car, e.player))}`;
};
/// The bracket, round by round: settled rounds from MatchSettled logs, the
/// live round from getMatches, and TBD placeholders for the rounds to come.
function bracketHtml(t) {
  if (t.status === 1 || t.status === 0) {
    return `<div class="bracket"><div class="bRound"><div class="bCol">${Array.from({ length: t.max }, (_, i) => `<div class="bMatch"><div class="who">${i < t.n ? entrantName(t, i) : '<span class="rec" style="color:var(--ink-dim)">open seat</span>'}</div></div>`).join('')}</div></div></div>`;
  }
  const rounds = {};
  for (const h of t.history) (rounds[h.round] = rounds[h.round] || {})[h.k] = { a: h.winner, b: h.loser, winner: h.winner, done: true, third: false, tip: h.tip, cranker: h.cranker };
  if (t.status === 2) for (const m of t.matches) { const r = rounds[t.round] = rounds[t.round] || {}; r[m.k] = Object.assign({}, m, r[m.k] || {}, { third: m.third }); }
  const played = Object.keys(rounds).map(Number).sort((a, b) => a - b);
  let alive = t.n; const totalRounds = []; while (alive > 1) { totalRounds.push(alive); alive = Math.ceil(alive / 2); }
  const cols = [];
  totalRounds.forEach((inPlay, ri) => {
    const r = ri + 1, ms = rounds[r];
    const title = inPlay === 2 ? 'Final' : inPlay <= 4 ? 'Semifinal' : `Round ${r}`;
    let body;
    if (ms) {
      body = Object.keys(ms).map(Number).sort((a, b) => a - b).map(k => {
        const m = ms[k];
        const who = (i) => `<div class="who ${m.done ? (m.winner === i ? 'win' : 'lose') : ''}"><span>${entrantName(t, i)}</span>${m.done && m.winner === i ? '<span>✓</span>' : ''}</div>`;
        const act = !m.done && t.status === 2 ? `<button class="btn amber small" data-bsettle="${t.id}:${k}" style="padding:4px 8px;font-size:11.5px">⚡ Settle${tipOf(t) > 0n ? ` · +${tipOf(t)} BYTES tip` : ''}</button>` : '';
        return `<div class="bMatch">${m.third ? '<span class="chipTag" style="justify-self:start;font-size:10px">3rd place</span>' : ''}${who(m.a)}${who(m.b)}${act}
          ${m.done ? `<span class="rec" style="font-size:10.5px;color:var(--ink-dim)">settled by ${isMe(m.cranker) ? 'you' : shortAddr(m.cranker)}${m.tip ? ` · tip ${m.tip}` : ''}</span>` : ''}</div>`;
      }).join('');
      if (r === t.round && t.bye && t.status === 2) body += `<div class="bMatch"><div class="who"><span>${entrantName(t, t.bye - 1)}</span><span class="chipTag">bye</span></div></div>`;
    } else {
      body = Array.from({ length: Math.floor(inPlay / 2) }, () => `<div class="bMatch" style="opacity:.5"><div class="who">TBD</div><div class="who">TBD</div></div>`).join('');
    }
    cols.push(`<div class="bRound"><div class="sectionTitle" style="margin:0">${title}</div><div class="bCol">${body}</div></div>`);
  });
  if (t.status === 3) {
    const medals = ['🥇', '🥈', '🥉'];
    const paid = paidPlacesN(t.n), wsum = paid * (paid + 1) / 2;
    const dist = (t.pot || t.stake * BigInt(t.n)) - (t.rake || 0n) - t.tipsPaid;
    cols.push(`<div class="bRound"><div class="sectionTitle" style="margin:0">Podium</div><div class="bCol">${t.places.slice(0, paid).map((p, k) =>
      `<div class="bMatch"><div class="who win"><span>${medals[k]} ${entrantName(t, p)}</span><span>+${(dist * BigInt(paid - k) / BigInt(wsum)).toString()}</span></div></div>`).join('')}</div></div>`);
  }
  return `<div class="bracket">${cols.join('')}</div>`;
}
async function renderBracketsView(host) {
  if (!host) return;
  if (!WE()) { host.innerHTML = ''; return; }
  if (!host.dataset.built) host.innerHTML = `<div class="sectionTitle" style="margin-top:18px">🏆 Brackets</div><div class="card" style="padding:14px 16px"><div class="rec" style="color:var(--ink-dim)">Reading brackets…</div></div>`;
  host.dataset.built = '1';
  if (!CAMP.data && WC()) { try { await loadCampaign(); } catch (e) {} }
  if (!CAMP.comm && WR()) { try { await loadCommunity(); } catch (e) {} }
  let br;
  try { br = await loadBrackets(); } catch (e) { host.innerHTML = `<div class="sectionTitle" style="margin-top:18px">🏆 Brackets</div><div class="card" style="padding:14px 16px"><div class="rec">⚠️ ${esc(e.message)}</div></div>`; return; }
  const dev = await isDevChain();
  const now = nowChain();
  if (CAMP.bsel === null || !br.tours.find(t => t.id === CAMP.bsel)) CAMP.bsel = (br.tours[0] || {}).id ?? null;
  const rows = br.tours.map(t => `<div class="rewardLine ${t.id === CAMP.bsel ? 'selRow' : ''}" data-bpick="${t.id}" style="cursor:pointer;${t.id === CAMP.bsel ? 'color:var(--mint)' : ''}">
      <span>#${t.id} · <b>${t.stake} BYTES</b> × ${t.n}/${t.max} · ${esc(contentName(t.content))}</span>
      <span class="chipTag ${TOUR_CHIP[t.status]}">${TOUR_STATUS[t.status]}${t.status === 2 ? ` · R${t.round}` : ''}</span></div>`).join('');
  const t = br.tours.find(x => x.id === CAMP.bsel);
  let detail = '';
  if (t) {
    const pot = t.stake * BigInt(t.n), tip = t.stake * BigInt(t.n) * BigInt(t.tipBps) / 10000n;
    const refundable = (t.status === 1 || t.status === 2) && now >= t.refundAt;
    const creator = isMe(t.creator);
    const acts = [];
    if (t.status === 1 && !t.entered && t.n < t.max) acts.push(`<button class="btn mint small" id="bEnter">🏁 Enter (${t.stake} BYTES)</button>`);
    if (t.status === 1 && dev && t.n < t.max) acts.push(`<button class="btn ghost small" id="bBots" title="Dev helper: other local accounts enter with the Genesis starter brains (you fund their stakes)">🤖 Fill ${t.max - t.n} seat${t.max - t.n === 1 ? '' : 's'} with bots</button>`);
    if (t.status === 1 && creator) acts.push(`<button class="btn amber small" id="bStart" ${t.n >= 2 ? '' : 'disabled title="needs 2+ entrants"'}>▶ Start the bracket</button>`, `<button class="btn ghost small" id="bCancel">✕ Cancel (refunds all)</button>`);
    if (t.status === 2) { const open = t.matches.filter(m => !m.done); if (open.length) acts.push(`<button class="btn amber small" id="bSettleAll">⚡ Settle all ${open.length}${tip > 0n ? ` (+${tip * BigInt(open.length)} BYTES tips)` : ''}</button>`); }
    if (refundable) acts.push(`<button class="btn amber small" id="bRefund">↩ Refund everyone${tip > 0n ? ` (+${tip} BYTES tip)` : ''}</button>`);
    else if ((t.status === 1 || t.status === 2) && dev) acts.push(`<button class="btn ghost small" id="bWarp" title="Dev helper: advance the chain clock past the refund window">⏩ Warp past refund window</button>`);
    if (CAMP.blast && CAMP.blast.id === t.id) acts.push(`<button class="btn ghost small" id="bWatch">▶ Watch last match</button>`);
    detail = `<div class="card" style="padding:14px 16px;margin-top:10px">
      <div style="display:flex;gap:12px;align-items:center;flex-wrap:wrap">
        <div class="bossMedal" style="border-color:var(--amber)">🏆</div>
        <div style="flex:1;min-width:0"><b style="font-size:16px">Bracket #${t.id}</b> <span class="chipTag ${TOUR_CHIP[t.status]}">${TOUR_STATUS[t.status]}</span>
          <div class="rec" style="font-size:12.5px;color:var(--ink-dim);margin-top:3px">by ${creator ? 'you' : shortAddr(t.creator)} · ${esc(contentName(t.content))} ·
            ${t.n}/${t.max} entrants · pays top ${paidPlacesN(Math.max(2, t.n))} · tip ${(t.tipBps / 100).toFixed(2)}%/match (${tip} BYTES) ·
            ${t.status >= 3 ? 'final' : now >= t.refundAt ? '<b style="color:var(--coral)">refund window open</b>' : `refundable after ${new Date(t.refundAt * 1000).toUTCString().slice(5, 22)}`}</div></div>
        <div class="stat" style="text-align:right"><span class="k">Pot</span><span class="v" style="color:var(--mint)">${pot} BYTES</span>
          <span class="rec" style="font-size:11px;color:var(--ink-dim)">rake ${(br.rake / 100).toFixed(1)}% to creators only${t.worldCreator === '0x' + '0'.repeat(40) && t.trackCreator === '0x' + '0'.repeat(40) ? ' (creatorless: 0)' : ''}</span></div>
      </div>
      ${bracketHtml(t)}
      ${CAMP.blast && CAMP.blast.id === t.id ? `<div class="rewardLine"><span>${CAMP.blast.text}</span></div>` : ''}
      <div class="modalBtns" style="justify-content:flex-start;flex-wrap:wrap;gap:6px;margin-top:8px">${acts.join('')}</div></div>`;
  }
  host.innerHTML = `<div class="sectionTitle" style="margin-top:18px">🏆 Brackets <span style="font-weight:600;letter-spacing:0;text-transform:none">· single elimination, 2-8 entrants, BYTES stakes</span></div>
    <div class="card" style="padding:14px 16px">
      <div class="sub" style="font-size:12.5px;color:var(--ink-dim);line-height:1.5">Entry stakes are the pot. Your brain is <b>frozen</b> into a clone when you enter. Each round is seeded by a future block, and <b>anyone</b> may settle a match and earn the creator-set tip.
        Ties go to a best-of-3 duel. If a bracket stalls past its refund window, anyone can refund every stake.</div>
      <div class="modalBtns" style="justify-content:flex-start;margin:10px 0 4px"><button class="btn mint small" id="bNew">＋ Create a bracket</button></div>
      ${rows || '<div class="rec" style="font-size:12px;color:var(--ink-dim)">No brackets yet.</div>'}
    </div>${detail}`;
  $('bNew').onclick = openCreateBracket;
  host.querySelectorAll('[data-bpick]').forEach(r => r.onclick = () => { SND.click(); CAMP.bsel = Number(r.dataset.bpick); renderBracketsView(host); });
  if (!t) return;
  const again = () => renderBracketsView(host);
  const tx = async (btn, label, sel, types, args) => { if (btn) btn.disabled = true; try { const r = await sendTx(label, sel, types, args, WE()); return r; } catch (e) { if (btn) btn.disabled = false; throw e; } };
  if ($('bEnter')) $('bEnter').onclick = () => openEnterBracket(t);
  if ($('bStart')) $('bStart').onclick = async () => { try { await tx($('bStart'), 'startTournament', BSEL.start, ['uint256'], [t.id]); SND.chime(); toast('▶ Bracket locked: round 1 is seeded by a future block.'); } catch (e) {} again(); };
  if ($('bCancel')) $('bCancel').onclick = async () => { try { await tx($('bCancel'), 'cancelTournament', BSEL.cancel, ['uint256'], [t.id]); toast('Bracket cancelled: every stake refunded.'); await refreshPet().catch(() => {}); renderPetPanel(); } catch (e) {} again(); };
  if ($('bRefund')) $('bRefund').onclick = async () => { try { await tx($('bRefund'), 'refundTournament', BSEL.refund, ['uint256'], [t.id]); SND.chime(); toast(`↩ Every stake refunded${tipOf(t) > 0n ? `; you earned the ${tipOf(t)} BYTES cranker tip` : ''}.`); await refreshPet().catch(() => {}); renderPetPanel(); } catch (e) {} again(); };
  if ($('bWarp')) $('bWarp').onclick = async () => { await devWarp(t.refundAt - nowChain() + 60); again(); };
  if ($('bBots')) $('bBots').onclick = async () => { $('bBots').disabled = true; try { await fillBracketBots(t); } catch (e) { toast('⚠️ bots: ' + (revertName(e.message) || e.message.slice(0, 80))); } again(); };
  if ($('bWatch')) $('bWatch').onclick = () => watchBracketMatch(t);
  const settle = async (k) => {
    await waitPastBlock(t.targetBlock);
    const rec = await sendTx('settleMatch', BSEL.settle, ['uint256', 'uint8'], [t.id, k], WE());
    const lg = receiptLogs(rec, BTOPIC.matchSettled)[0];
    if (lg) {
      const a = logArgs(lg, ['uint8', 'uint8', 'uint8', 'uint8', 'address', 'uint256']);
      CAMP.blast = { id: t.id, winner: Number(a[2]), loser: Number(a[3]), text: `⚡ Match settled: <b>${entrantName(t, Number(a[2]))}</b> beat ${entrantName(t, Number(a[3]))}${BigInt(a[5]) ? ` · you earned <b>${a[5]} BYTES</b>` : ''}` };
    } else CAMP.blast = { id: t.id, text: '⚡ Round re-armed (its seed block aged out): settle again in a few blocks.' };
  };
  host.querySelectorAll('[data-bsettle]').forEach(b => b.onclick = async () => {
    b.disabled = true;
    try { await settle(Number(b.dataset.bsettle.split(':')[1])); SND.chime(); await refreshPet().catch(() => {}); renderPetPanel(); } catch (e) { b.disabled = false; return; }
    again();
  });
  if ($('bSettleAll')) $('bSettleAll').onclick = async () => {
    $('bSettleAll').disabled = true;
    try { for (const m of t.matches.filter(x => !x.done)) await settle(m.k); SND.fanfare(); await refreshPet().catch(() => {}); renderPetPanel(); } catch (e) {}
    again();
  };
}
const tipOf = (t) => t.stake * BigInt(t.n) * BigInt(t.tipBps) / 10000n;
function contentName(ct) {
  const track = Number(ct[0]), worldId = Number(ct[1]);
  if (worldId) { const w = CAMP.comm && CAMP.comm.worlds.find(x => x.id === worldId); return `🪐 #${worldId}${w ? ' ' + w.name : ''} · track #${track}`; }
  for (const w of (CAMP.data ? CAMP.data.worlds : [])) {
    if (w.trial === track) return `${wName(w.id)} trial (#${track})`;
    const i = w.rungs.indexOf(track); if (i >= 0) return `${wName(w.id)} R${i + 1} (#${track})`;
  }
  return `track #${track}`;
}
async function devWarp(sec) {
  sec = Math.max(60, Math.ceil(sec));
  if (RPC._demo) RPC._demo.warp(sec);
  else {
    try { await RPC.rpc('evm_increaseTime', [sec]); await RPC.rpc('evm_mine', []); }
    catch (e) { toast('Clock warp unavailable on this chain.'); return; }
  }
  toast(`⏩ Clock +${Math.round(sec / 3600)}h`);
  try { await refreshPet(); renderPetPanel(); } catch (e) {}   // re-syncs clockOffset to the chain's time
}
/// A bot's OWN fieldable car (the escrow refuses anyone else's brain): its W1
/// bud in slot 0, made on first use exactly as a player would — faucet 4 test
/// USDC (MockUSDC), mint a Genesis starter (3 USDC), bud it into the first
/// rootable world (1 USDC). Returns the bud's FieldGate ref.
async function botBudRef(bot, line) {
  const root = (CAMP.data ? CAMP.data.worlds : []).find(w => w.rootable);
  if (!root) throw new Error('no rootable world on this deployment');
  const has = await rcall(WC(), CSEL.wcBudInfo, ['address', 'uint32', 'uint8'], [bot, root.id, 0], ['bool', 'bool', 'uint32', 'uint32', 'uint256big']).catch(() => [false]);
  if (has[0]) return budRef(FIELD_WC, root.id, 0);
  await RPC.sendFrom(bot, USDC(), SEL.usdcMint, ['address', 'uint256'], [bot, '4000000']);
  await RPC.sendFrom(bot, USDC(), SEL.usdcApprove, ['address', 'uint256'], [GENESIS(), '3000000']);
  await RPC.sendFrom(bot, USDC(), SEL.usdcApprove, ['address', 'uint256'], [WC(), '1000000']);
  const rec = await RPC.sendFrom(bot, GENESIS(), SEL.genMintStarter, ['uint8'], [line % 3]);
  const lg = receiptLogs(rec, STARTER_MINTED)[0];
  if (!lg) throw new Error('starter mint: no StarterMinted log');
  const pet = BigInt(lg.topics[2]);
  await RPC.sendFrom(bot, WC(), CSEL.wcBudFromPet, ['uint32', 'uint8', 'uint256', 'uint32'], [root.id, 0, pet.toString(), rnd32() >>> 0]);
  return budRef(FIELD_WC, root.id, 0);
}
const STARTER_MINTED = '0x521400fce44e0fe74750afca4ab39da234f69b04e068aa6468d5905939509b20'; // StarterMinted(uint8 indexed,uint256 indexed,address indexed)
/// Dev helper (anvil / demo): the other local accounts fill the open seats,
/// each fielding ITS OWN bud of a Genesis starter (botBudRef). You fund each
/// bot's stake (a BYTES transfer), so a solo tester can run a whole bracket
/// end to end.
async function fillBracketBots(t) {
  const accts = ((await RPC.rpc('eth_accounts', [])) || []).filter(a => !isMe(a));
  const taken = new Set(t.entrants.map(e => String(e.player).toLowerCase()));
  const bots = accts.filter(a => !taken.has(String(a).toLowerCase())).slice(0, t.max - t.n);
  if (!bots.length) { toast('No spare local accounts to field bots.'); return; }
  const bal = BigInt(await call1(TOKEN(), '70a08231', ['address'], [RPC.from], 'uint256big'));
  if (bal < t.stake * BigInt(bots.length)) { toast(`Funding ${bots.length} bots needs ${t.stake * BigInt(bots.length)} BYTES; you have ${bal}.`); return; }
  for (let i = 0; i < bots.length; i++) {
    await RPC.send(TOKEN(), BSEL.bytesTransfer, ['address', 'uint256'], [bots[i], t.stake.toString()]);
    const ref = await botBudRef(bots[i], t.n + i);
    await RPC.sendFrom(bots[i], WE(), BSEL.enter, ['uint256', 'uint256', 'bytes32'], [t.id, ref.toString(), '0x' + rnd32().toString(16).padStart(64, '0')]);
  }
  toast(`🤖 ${bots.length} bot${bots.length === 1 ? '' : 's'} entered.`);
  await refreshPet().catch(() => {}); renderPetPanel();
}
async function watchBracketMatch(t) {
  try {
    const lr = await chGetLastRace(WE());
    const track = await chGetTrack(Number(t.content[0]));
    const b = CAMP.blast || {};
    const nm = (i) => String(entrantName(t, i)).replace(/<[^>]+>/g, '');
    playReplay(lr, 0, { track, meta: { 0: { name: nm(b.winner === undefined ? 0 : Math.min(b.winner, b.loser)), color: '#4ef0b2' }, 1: { name: nm(b.winner === undefined ? 1 : Math.max(b.winner, b.loser)), color: '#ffc94d' } },
      world: { title: `🏆 Bracket #${t.id}`, intro: String(b.text || '').replace(/<[^>]+>/g, ''), onDone: () => switchTab('arena') } });
  } catch (e) { toast('No replay for that match.'); }
}
async function openEnterBracket(t) {
  const cars = myFieldableCars();
  if (!cars.length) { toast('Hatch a pet or bud a car first.'); return; }
  const bal = BigInt(await call1(TOKEN(), '70a08231', ['address'], [RPC.from], 'uint256big').catch(() => 0n));
  showModal(`<h2>🏁 Enter bracket #${t.id}</h2>
    <div class="sub">Your car's brain is <b>frozen</b> into a clone now: training it later changes nothing in this bracket. The stake is burned into the pot.</div>
    <div class="formGrid"><label class="full">Field<select id="beCar">${cars.map((c, i) => `<option value="${i}">${esc(c.label)}</option>`).join('')}</select></label></div>
    <div class="rewardLine" style="margin-top:10px"><span>Entry stake</span><b>${t.stake} BYTES</b></div>
    <div class="rec" style="font-size:12px;color:${bal >= t.stake ? 'var(--ink-dim)' : 'var(--coral)'}">Wallet ${bal} BYTES${bal >= t.stake ? '' : ' · not enough'}</div>
    <div class="modalBtns"><button class="btn ghost" id="mCancel">Cancel</button><button class="btn mint" id="mEnter" ${bal >= t.stake ? '' : 'disabled'}>Enter</button></div>`);
  $('mCancel').onclick = closeModal;
  $('mEnter').onclick = async () => {
    const c = cars[Number($('beCar').value)];
    $('mEnter').disabled = true;
    try {
      await sendTx('enterTournament', BSEL.enter, ['uint256', 'uint256', 'bytes32'], [t.id, c.ref, '0x' + rnd32().toString(16).padStart(64, '0')], WE());
      SND.chime(); closeModal(); toast(`🏁 ${c.label} entered bracket #${t.id}.`);
      await refreshPet().catch(() => {}); renderPetPanel();
      await renderBracketsView($('bracketPanel'));
    } catch (e) { $('mEnter').disabled = false; }
  };
}
function openCreateBracket() {
  const opts = bracketContentOptions();
  if (!opts.length) { toast('No raceable content found on this deployment.'); return; }
  showModal(`<h2>🏆 Create a bracket</h2>
    <div class="sub">Single elimination. The stake is per entry; the pot is the sum of entries. Everything is fixed at creation.</div>
    <div class="formGrid">
      <label class="full">Content<select id="bcContent">${opts.map((o, i) => `<option value="${i}">${esc(o.label)}</option>`).join('')}</select></label>
      <label>Entrants<select id="bcN">${[2, 3, 4, 5, 6, 7, 8].map(n => `<option value="${n}" ${n === 4 ? 'selected' : ''}>${n}</option>`).join('')}</select></label>
      <label title="Per entry, burned into the pot">Stake (BYTES)<input id="bcStake" value="20"></label>
      <label title="Paid from the pot to whoever settles each match (bps of the pot). Cap: tip × matches ≤ 2% of the pot">Settler tip (bps/match)<input id="bcTip" value="25"></label>
      <label title="After this, anyone can refund an unsettled bracket (1-90 days)">Refund window (days)<input id="bcDays" value="7"></label>
    </div>
    <div id="bcSum" class="card" style="padding:10px 12px;margin-top:10px;background:var(--card2)"></div>
    <div class="modalBtns"><button class="btn ghost" id="mCancel">Cancel</button><button class="btn mint" id="mCreate" style="flex:2">Create bracket</button></div>`);
  $('mCancel').onclick = closeModal;
  const sum = () => {
    const n = Number($('bcN').value), stake = Math.max(0, Math.floor(Number($('bcStake').value) || 0)), tipBps = Math.max(0, Math.floor(Number($('bcTip').value) || 0));
    const days = Number($('bcDays').value), mm = maxMatchesN(n), pot = stake * n, cap = Math.floor(200 / mm);
    const ok = tipBps * mm <= 200 && days >= 1 && days <= 90 && stake >= 1;
    const paid = paidPlacesN(n), w = paid * (paid + 1) / 2;
    $('bcSum').innerHTML = `<div class="rewardLine"><span>Full pot</span><b>${pot} BYTES</b></div>
      <div class="rewardLine"><span>Matches (incl. 3rd place for 7+)</span><b>${mm}</b></div>
      <div class="rewardLine"><span>Tip per settled match</span><b style="color:${tipBps * mm <= 200 ? 'var(--ink)' : 'var(--coral)'}">${Math.floor(pot * tipBps / 10000)} BYTES${tipBps * mm > 200 ? ` · over the 2% cap (max ${cap} bps)` : ''}</b></div>
      <div class="rewardLine"><span>Paid places</span><b>${Array.from({ length: paid }, (_, k) => `${['🥇', '🥈', '🥉'][k]} ${Math.round((paid - k) / w * 100)}%`).join(' · ')}</b></div>
      ${days < 1 || days > 90 ? '<div class="rec" style="color:var(--coral)">Refund window must be 1-90 days.</div>' : ''}`;
    $('mCreate').disabled = !ok;
  };
  ['bcN', 'bcStake', 'bcTip', 'bcDays'].forEach(id => { $(id).oninput = sum; $(id).onchange = sum; });
  sum();
  $('mCreate').onclick = async () => {
    const o = opts[Number($('bcContent').value)];
    const n = Number($('bcN').value), stake = Math.floor(Number($('bcStake').value)), tipBps = Math.floor(Number($('bcTip').value)), days = Number($('bcDays').value);
    $('mCreate').disabled = true;
    try {
      await sendTx('createTournament', BSEL.create, [CONTENT_T, 'uint256', 'uint8', 'uint64', 'uint16'], [o.content, stake, n, Math.round(days * 86400), tipBps], WE());
      CAMP.bsel = Number(await call1(WE(), BSEL.count, [], [], 'uint256')) - 1;
      SND.fanfare(); closeModal(); toast(`🏆 Bracket #${CAMP.bsel} is open.`);
      await renderBracketsView($('bracketPanel'));
    } catch (e) { $('mCreate').disabled = false; }
  };
}
window.renderBracketsView = renderBracketsView;

window.CAMPAIGN = {
  render: renderWorlds,
  renderBrackets: async () => { if (typeof window.renderBracketsView === 'function') await window.renderBracketsView($('bracketPanel')); },
};
