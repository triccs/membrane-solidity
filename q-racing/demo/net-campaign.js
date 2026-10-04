'use strict';
/* ============================================================================
   DEMO BACKEND, part 2 — the 2026-09-28 surfaces, mirrored in JS.
   demo/net-local.js dispatches every call/send/rpc here FIRST (DEMO_EXT); a
   handler returns `undefined` to fall through. The UI never sees this file:
   it talks to the identical RPC surface (init / call / send / rpc / from /
   addr) and routes by the same `to` address + selector it uses on chain.

   Mirrored contracts (constants below track the Solidity; change both):
     - MockUSDC (practice ledger: balanceOf / allowance / approve / mint)
     - Genesis (mintStarter: 3 USDC, a bud of a certified line on ENGINE.chain)
     - Treasury (fees accrue; weekly Monday pot: entries, closeWeek, claim)
   Races run on ENGINE.chain (demo/engine.js — the byte-exact QRaceEngine
   port), never on the legacy twin. Campaign content (tracks, protocols, the M5
   deck, starter brains) comes from demo/campaign-data.js, a snapshot of the
   on-chain registration (scripts/dump-demo-campaign.js).
   ========================================================================== */
const DEMO_EXT = (() => {
  const KEY = 'pocket-gp-demo-campaign-v1';
  let B = null;          // net-local bridge (S, CHAIN, DEMO_ADDR, ADDR, ...)
  let E = null;          // persisted extension state
  const USDC_START = 25_000_000;   // 25 practice USDC

  // ---------------------------------------------------------------- constants
  const GENESIS_MINT_FEE = 3_000_000;    // Genesis.MINT_FEE
  const GENESIS_MUTATE_PCT = 15;         // Genesis.MUTATE_PCT
  const BREED_FEE = 2_000_000;           // Breeding.BREED_FEE
  const BUD_FEE = 1_000_000;             // WorldCampaign.BUD_FEE

  const SEL = {
    // ERC-20 (routed by `to`)
    balanceOf: '70a08231', allowance: 'dd62ed3e', approve: '095ea7b3', mint: '40c10f19', transfer: 'a9059cbb',
    // PocketGP / Breeding / WorldCampaign fee constants
    breedFee: '1037c469', budFee: '82138247',
    // Genesis
    genMintStarter: 'cef3368d', genStarterLines: 'a9db850e', genLinesSet: '1b0dc83b', genMintFee: 'd7bf81a3',
    // Treasury
    trUnassigned: '73afce6e', trReserved: 'fe60d12c', trWeekOf: 'b5c29887', trWeekInfo: '5e205ed5',
    trEntryOf: 'ad9c5b83', trClaimed: 'a4c88260', trClaim: 'ea8dc2fd', trMondayEnd: '231a75a1',
    trIsMonday: '4224e801', trSink: 'c74e820e', trCloseWeek: '61a7e1ca',
  };
  const MONDAY_ENTRY_TOPIC = '0x5397e3379a7242a977bf6cce931acb17c183254bc5a5dc2d34dd70248cd04000';
  const ZERO = '0x' + '0'.repeat(40);
  const big = (x) => BigInt(x);
  const num = (x) => Number(x);
  const lc = (a) => String(a).toLowerCase();
  const hexBytesTop = (h) => { h = String(h).replace(/^0x/, ''); const o = new Uint8Array(h.length / 2); for (let i = 0; i < o.length; i++) o[i] = parseInt(h.slice(i * 2, i * 2 + 2), 16); return o; };

  function fresh() {
    return {
      usdc: USDC_START, allow: {},              // practice USDC ledger (micro-USDC)
      erc: { cdt: {}, bytes: {} },              // CDT/BYTES allowances by spender
      treasury: { bal: 0, reserved: 0, unassigned: 0, weeks: {}, entries: {}, claimed: {} },
      brains: {},                               // carId -> {kind, words|table} (ENGINE.chain persistence)
      log: [],                                  // synthesized event log (eth_getLogs)
      block: 1,
    };
  }
  // BigInts (carIds, log args) survive the round trip as {$b: "123"}.
  const replacer = (k, v) => (typeof v === 'bigint' ? { $b: v.toString() } : v instanceof Uint8Array ? { $u8: Array.from(v) } : v);
  const reviver = (k, v) => (v && typeof v === 'object' && typeof v.$b === 'string' ? BigInt(v.$b) : v && typeof v === 'object' && Array.isArray(v.$u8) ? Uint8Array.from(v.$u8) : v);
  function load() {
    try { const raw = localStorage.getItem(KEY); if (raw) { E = Object.assign(fresh(), JSON.parse(raw, reviver)); return; } } catch (e) {}
    E = fresh();
  }
  function save() {
    try { localStorage.setItem(KEY, JSON.stringify(E, replacer)); }
    catch (e) { console.warn('demo campaign save failed', e); }
  }

  // ------------------------------------------------ ENGINE.chain persistence
  // The chain core is in-memory; every brain the extension creates (starters,
  // buds, ghosts, clones) is written back to E.brains and rehydrated at init.
  const idKey = (id) => big(id).toString();
  function persistBrain(id) {
    const C = B.CHAIN;
    const nn = C.getNNBrain(big(id));
    if (nn.kind === 255) return;   // scripted cars persist via E.scripts
    if (nn.kind !== 0) E.brains[idKey(id)] = { kind: nn.kind, words: nn.words.map(String) };
    else {
      const t = C.tabular(big(id));
      E.brains[idKey(id)] = { kind: 0, table: [...t.entries()] };
    }
  }
  function rehydrate() {
    const C = B.CHAIN;
    for (const k in (E.scripts || {})) { try { C.registerScriptedCar(big(k), E.scripts[k]); } catch (e) {} }
    for (const k in E.brains) {
      const b = E.brains[k];
      if (b.kind === 0) C.setTabular(big(k), new Map(b.table.map(([h, q]) => [h, q.slice()])));
      else { C.setBrainKind(big(k), b.kind, 0); C.setNNBrainWeights(big(k), b.words.map(big)); }
    }
  }

  // ------------------------------------------------------------ USDC ledger
  /// transferFrom(me -> treasury) by `spender`: allowance + balance checks,
  /// exactly the MockUSDC semantics every fee path relies on.
  function pullUsdc(spender, amount) {
    amount = num(amount);
    if (amount <= 0) return;
    const a = E.allow[spender] || 0;
    if (a < amount) throw new Error('usdc: allowance (approve first)');
    if (E.usdc < amount) throw new Error('usdc: balance');
    E.allow[spender] = a - amount;
    E.usdc -= amount;
    E.treasury.bal += amount;
    save();
  }
  function emit(address, topics, extra) {
    E.block++;
    E.log.push(Object.assign({ address, topics, data: '0x', blockNumber: E.block }, extra || {}));
    if (E.log.length > 2000) E.log.splice(0, E.log.length - 2000);
  }

  // ---------------------------------------------------------------- Genesis
  function starterLine(i) { return (typeof CAMPAIGN_DATA !== 'undefined' && CAMPAIGN_DATA.starters[i]) || null; }
  function ensureStarterBrains() {
    const C = B.CHAIN;
    for (let i = 0; i < 3; i++) {
      const l = starterLine(i); if (!l) continue;
      if (C.getNNBrain(big(l.carId)).kind === l.kind) continue;
      C.setBrainKind(big(l.carId), l.kind, 0);
      C.setNNBrainWeights(big(l.carId), l.words.map(big));
    }
  }
  function mintStarter(line) {
    line = num(line);
    const l = starterLine(line);
    if (line > 2) throw new Error('BadLine');
    if (!l) throw new Error('LineNotSet');
    pullUsdc(B.ADDR.genesis, GENESIS_MINT_FEE);
    const id = B.hatchToken('', { bred: true, graduated: l.kind !== 0 });
    // Genesis.mintStarter: setBrainKind(kind-of-line) + breedBrains(line, line, child, seed, 15, 100)
    const seed = B.rnd32();
    B.CHAIN.setBrainKind(big(id), l.kind, seed);
    B.CHAIN.breedBrains(big(l.carId), big(l.carId), big(id), seed, GENESIS_MUTATE_PCT, 100);
    persistBrain(id);
    return id;
  }

  // --------------------------------------------------------------- Treasury
  // Calendar mirrors Treasury.sol: day = ts/1d; Monday <=> (day+3)%7==0;
  // week = (day+3)/7; mondayEnd(w) = (7w-3+1) days.
  const dayOf = (ts) => Math.floor(num(ts) / 86400);
  const isMonday = (ts) => (dayOf(ts) + 3) % 7 === 0;
  const weekOf = (ts) => Math.floor((dayOf(ts) + 3) / 7);
  const mondayEnd = (w) => (num(w) * 7 - 3 + 1) * 86400;
  const T = () => E.treasury;
  function week(w) { return T().weeks[w] || (T().weeks[w] = { entrants: 0, closed: false, share: 0 }); }
  /// WorldLoops.claimDaily -> treasury.recordDailyFinisher (achieved dailies).
  function recordDailyFinisher(carId, payee) {
    const now = B.nowSec();
    if (!isMonday(now)) return false;
    const w = weekOf(now), k = idKey(carId);
    T().entries[w] = T().entries[w] || {};
    if (T().entries[w][k]) return false;
    T().entries[w][k] = payee;
    week(w).entrants++;
    emit(B.ADDR.treasury, [MONDAY_ENTRY_TOPIC, '0x' + big(w).toString(16).padStart(64, '0'),
      '0x' + big(carId).toString(16).padStart(64, '0'), '0x' + lc(payee).slice(2).padStart(64, '0')]);
    return true;
  }
  function closeWeek(w) {
    const wk = week(w);
    if (wk.closed) return;
    if (B.nowSec() < mondayEnd(w)) throw new Error('WeekOpen');
    wk.closed = true;
    if (wk.entrants === 0) return;
    const share = Math.floor(T().unassigned / wk.entrants);
    wk.share = share;
    T().unassigned -= share * wk.entrants;
  }
  function claimWeek(w, carId) {
    const k = idKey(carId);
    const payee = (T().entries[w] || {})[k];
    if (!payee) throw new Error('NotEntered');
    T().claimed[w] = T().claimed[w] || {};
    if (T().claimed[w][k]) throw new Error('AlreadyClaimed');
    closeWeek(w);
    T().claimed[w][k] = true;
    const amt = week(w).share;
    T().reserved -= amt;
    if (lc(payee) === lc(B.DEMO_ADDR)) E.usdc += amt;
  }

  // ------------------------------------------------------------ dispatchers
  const EXT_ADDRS = () => [B.ADDR.usdc, B.ADDR.genesis, B.ADDR.treasury];
  function call(to, sel, types, args) {
    if (!B) return undefined;
    if (to === B.ADDR.usdc) {
      if (sel === SEL.balanceOf) return [lc(args[0]) === lc(B.DEMO_ADDR) ? big(E.usdc) : 0n];
      if (sel === SEL.allowance) return [big(E.allow[args[1]] || 0)];
      return undefined;
    }
    if (to === B.ADDR.breeding && sel === SEL.breedFee) return [big(BREED_FEE)];
    if (to === B.ADDR.genesis) {
      switch (sel) {
        case SEL.genMintFee: return [big(GENESIS_MINT_FEE)];
        case SEL.genStarterLines: return [[0, 1, 2].map(i => starterLine(i) ? starterLine(i).carId : 0)];
        case SEL.genLinesSet: return [[0, 1, 2].filter(i => starterLine(i)).length];
      }
    }
    if (to === B.ADDR.treasury) {
      switch (sel) {
        case SEL.trUnassigned: return [big(T().unassigned)];
        case SEL.trReserved: return [big(T().reserved)];
        case SEL.trWeekOf: return [weekOf(args[0])];
        case SEL.trIsMonday: return [isMonday(args[0])];
        case SEL.trMondayEnd: return [mondayEnd(args[0])];
        case SEL.trSink: return [ZERO];
        case SEL.trWeekInfo: { const wk = week(num(args[0])); return [wk.entrants, wk.closed, big(wk.share)]; }
        case SEL.trEntryOf: return [((T().entries[num(args[0])] || {})[idKey(args[1])]) || ZERO];
        case SEL.trClaimed: return [!!((T().claimed[num(args[0])] || {})[idKey(args[1])])];
      }
    }
    for (const h of CALL_HANDLERS) { const r = h(to, sel, types, args); if (r !== undefined) return r; }
    return undefined;
  }
  function send(to, sel, types, args) {
    if (!B) return undefined;
    let r = botSend(to, sel, types, args);
    if (r !== undefined) { E.block++; save(); return r; }
    if (to === B.ADDR.usdc) {
      if (sel === SEL.approve) { E.allow[args[0]] = num(args[1]); r = { status: '0x1' }; }
      else if (sel === SEL.mint) { if (lc(args[0]) === lc(B.DEMO_ADDR)) E.usdc += num(args[1]); r = { status: '0x1' }; }
    } else if (to === B.ADDR.genesis && sel === SEL.genMintStarter) { mintStarter(args[0]); r = { status: '0x1' }; }
    else if (to === B.ADDR.treasury && sel === SEL.trClaim) { claimWeek(num(args[0]), args[1]); r = { status: '0x1' }; }
    else if (to === B.ADDR.treasury && sel === SEL.trCloseWeek) { closeWeek(num(args[0])); r = { status: '0x1' }; }
    else for (const h of SEND_HANDLERS) { r = h(to, sel, types, args); if (r !== undefined) break; }
    if (r !== undefined) { E.block++; save(); }
    return r;
  }
  function rpc(method, params) {
    if (!B) return undefined;
    if (method === 'eth_accounts') return Promise.resolve([B.DEMO_ADDR].concat(BOT_ADDRS));
    if (method === 'web3_sha3') return Promise.resolve(ENGINE.chain.toHex(ENGINE.chain.keccak256(hexBytesTop(params[0]))));
    // simulated blocks (the daily wager's future-blockhash seed): every tx
    // mines one block; evm_mine advances without a tx
    if (method === 'eth_blockNumber') return Promise.resolve('0x' + E.block.toString(16));
    if (method === 'evm_mine') { E.block++; save(); return Promise.resolve('0x0'); }
    if (method === 'eth_getLogs') {
      const f = (params && params[0]) || {};
      if (!EXT_ADDRS().concat(LOG_ADDRS).includes(f.address)) return undefined;
      const want = f.topics || [];
      return E.log.filter(lg => lg.address === f.address && want.every((t, i) => t === null || t === undefined || lc(lg.topics[i] || '') === lc(t)));
    }
    return undefined;
  }

  // later phases register here (worlds, community, IG, brackets)
  const CALL_HANDLERS = [], SEND_HANDLERS = [], LOG_ADDRS = [];

  // ================================================== phase 2: the campaign
  // WorldCampaign + MirrorChapter + WorldLoops on ENGINE.chain, over the
  // snapshotted content (CAMPAIGN_DATA). Every constant mirrors the Solidity.
  const WC_SLOTS = 9, WC_MUTATE = 15, TRIAL_RACES = 8, TRIAL_EPS = 4, TRAIN_CAP = 16, PROBE_DUE = 16;
  const NN_ALPHA = 6250, TAB_ALPHA = 100000;
  const MC_CARD_BLOCK = 8, MC_EXAM_RACES = 8, MC_EXAM_EPS = 4, MC_EXAM_DNF = 100;
  const WL_DAILY_REWARD = 40;
  const WSEL = {
    wcWorldCount: '7bb66481', wcWorldInfo: 'dd00e072', wcWorldMode: 'ecbc94c9', wcWorldRules: 'a4958b4d',
    wcBudInfo: 'ee987db1', wcBudGeneration: '725f8157', wcBudCarId: '40d95903', wcBudFee: '82138247',
    wcBudFromPet: 'd382f0c3', wcBudFromBud: '80b25727', wcDeleteBud: '80012326', wcTrain: 'e540548b', wcTrial: '72b6c4e3',
    // the probe-gated curriculum (2026-09-30)
    wcGateInfo: 'cc6cf5c7', wcRungState: '345636b0', wcProbe: '43bd1609', wcProbePoolOf: '9bd0d15c', wcTrialPoolOf: '45aef2f5', wcPrereqsOf: '3012de6c',
    // the Trial lock, lineage retention, the stop rule (owner rulings 2026-10-02)
    wcLineageOf: '89f176ca', wcRetain: '75c8ebb2',
    mcCount: 'a9d1225c', mcInfo: '9cfe903b', mcWorld: 'aacaf6a0', mcRaces: 'c89d04e6', mcPassed: '8b789171',
    mcTrain: '16c1f932', mcPass: '5d9c2efe',
    wlToday: 'b74e452b', wlDailyReward: '87fbee32', wlDailyLive: '025ff433', wlDailyClaimed: '345f700d',
    wlClaimDaily: '0fa4de56', wlGhost: 'bc7f8176', wlGhostLive: 'fc16ca57',
    // the solo daily's skill target (2026-10-04, dailies-difficulty §7)
    wlDailyTarget: '1418f065', wlDailyTargetOf: '56ad1e03',
    // the trial-track ghost wager (owner rulings 2026-10-03: the daily wager's model)
    wlChallenge: '6fc6c04d', wlSettle: '04f90786', wlGhostCommits: '755848d2', wlGhostWagered: '383a1943',
    brainKind: 'acbcc6f0', getTrack: '629058ca', getLastRace: 'fe9d2621',
  };
  const TOPICS = {
    budded: '0x551567564a1bb458232c18a78ced7f2cf158fbe3d1121e1bca40021bd73da1aa',
    trial: '0x5078e59b17c7cdd1e20bfa790e59af21c9ef36129bfb58dee06d089aee2938c8',
    probe: '0xf46d7d5785e431d285210d9c19dbbf8042e6577f73eed1e8b1c797fe0146c318',
    retain: '0xa38c6ef409521da036fa22421534d02cbcebb9a1b32db50df824a902705cd13d',
    dailyRun: '0xceabae86fa4fe0d2791518ca3aaba1c0efd943f73bb8132acd5095930b8e5dac',
    dailyTimed: '0x55bdc7295087450f4d5079e8d4248e14adfee5697a043f1149c00200dd97f6e5',   // DailyTimed(address,uint32,uint32,uint16,uint16)
    ghostSettled: '0xccf0544709ee4b2af0c195ce51aef269e3760ccdf2f1b47ce9cf51dfac598b4e',   // WorldGhostSettled(address,uint32,uint32,uint256,bool,uint256,uint32,bool)
    ghostCommitted: '0x006746d5f6d91c413238523e9eb8702aa77dfc2e143b7a70872ebfb96f3c2161', // WorldGhostCommitted(address,uint32,uint32,uint8,uint256,uint256,uint64)
    chapterPassed: '0x565dd9f185d27a54c408363dc898e0ce9baad3fae09aadcb2c625ad7cf5b41d5',
  };
  const pad32 = (v) => '0x' + BigInt.asUintN(256, BigInt(v)).toString(16).padStart(64, '0');
  const padAddr = (a) => '0x' + lc(a).slice(2).padStart(64, '0');
  const CD = () => (typeof CAMPAIGN_DATA !== 'undefined' ? CAMPAIGN_DATA : { worlds: [], chapters: [], tracks: {}, starters: [] });
  // ---- packed keccak ids (abi.encodePacked) ----
  const K = () => ENGINE.chain;
  function packed(parts) {   // [['str', 'WC.bud'], ['addr', a], ['u32', n], ['u8', n], ['u256', n]]
    const out = [];
    for (const [t, v] of parts) {
      if (t === 'str') for (const ch of new TextEncoder().encode(v)) out.push(ch);
      else if (t === 'addr') { const h = lc(v).slice(2).padStart(40, '0'); for (let i = 0; i < 40; i += 2) out.push(parseInt(h.slice(i, i + 2), 16)); }
      else { const bytes = { u8: 1, u16: 2, u32: 4, u256: 32 }[t]; let x = BigInt.asUintN(bytes * 8, BigInt(v)); const tmp = []; for (let i = 0; i < bytes; i++) { tmp.unshift(Number(x & 0xFFn)); x >>= 8n; } out.push(...tmp); }
    }
    return Uint8Array.from(out);
  }
  const kec = (parts) => BigInt(K().toHex(K().keccak256(packed(parts))));
  const budCarId = (player, w, slot) => kec([['str', 'WC.bud'], ['addr', player], ['u32', w], ['u8', slot]]);
  // ---- campaign tracks on ENGINE.chain (on-chain id -> chain id) ----
  const TRK = {};
  function trk(onchainId) {
    if (num(onchainId) >= 800 && num(onchainId) < 900) return B.wsChainTrack(num(onchainId) - 800);   // Workshop (community) track
    const k = String(num(onchainId));
    if (TRK[k] === undefined) {
      const t = CD().tracks[k] || (E.dm && E.dm.tracks[k]) || (E.ft && E.ft.tracks[k]); if (!t) throw new Error('no track ' + k);
      const tiles = []; for (let i = 0; i < t.tiles.length; i += 2) tiles.push(parseInt(t.tiles.slice(i, i + 2), 16));
      TRK[k] = B.CHAIN.addTrack(t.w, t.h, tiles);
    }
    return TRK[k];
  }
  const modeObj = (m) => ({ winCondition: m[0], carHp: m[1], smashReward: m[2], smashTeam: m[3], hitReward: m[4], hitPenalty: m[5],
    harvestReward: m[6], harvestTeam: m[7], ripenTicks: m[8], winEventClass: m[9], winEventTeam: m[10], tileClasses: m[11],
    carryEnabled: m[12], deliverReward: m[13], deliverTeam: m[14], rulesVersion: m[15] });
  const hexBytes = (h) => { h = String(h).replace(/^0x/, ''); const o = new Uint8Array(h.length / 2); for (let i = 0; i < o.length; i++) o[i] = parseInt(h.slice(i * 2, i * 2 + 2), 16); return o; };
  const world = (w) => CD().worlds[num(w) - 1];
  function wcState() { return E.wc || (E.wc = { buds: {}, gen: {}, walk: {} }); }
  function bud(w, slot) { const st = wcState(); st.buds[w] = st.buds[w] || {}; return st.buds[w][slot] || null; }
  function eventTally(res, cls) {
    const lr = res.lastRace;
    if (cls === 3) return lr.delivers && lr.delivers.length ? lr.delivers[0] : 0;
    return lr.harvests && lr.harvests.length ? lr.harvests[0] : 0;
  }
  /// CampaignLib.race on ENGINE.chain, parking the play-by-play for the UI.
  function race(ids, onchainTrack, cfg) {
    const res = B.CHAIN.runRace(B.DEMO_ADDR, ids.map(big), trk(onchainTrack), cfg);
    B.setLastRaceFromChain(res);
    return res;
  }
  /// Bind a pet's tabular brain into the chain core (demo pets live on the
  /// legacy twin; the SAME Map<hash,int8[4]> works in both cores).
  function ensurePetBrain(petId) {
    if (B.CHAIN.getNNBrain(big(petId)).kind !== 0) return;
    const br = B.tokenBrain(petId);
    if (br) B.CHAIN.setTabular(big(petId), br);
  }
  function budLike(parentCarId, childId, seed) {   // CampaignLib.bud
    const kind = B.CHAIN.getNNBrain(big(parentCarId)).kind;
    B.CHAIN.setBrainKind(big(childId), kind, seed >>> 0);
    B.CHAIN.breedBrains(big(parentCarId), big(parentCarId), big(childId), seed >>> 0, WC_MUTATE, 100);
    persistBrain(childId);
  }
  function wcBud(w, slot, parentCarId, seed, fromPet, lineage) {
    w = num(w); slot = num(slot);
    if (slot >= WC_SLOTS) throw new Error('BadSlot');
    pullUsdc(B.ADDR.worldCampaign, BUD_FEE);
    const st = wcState();
    st.gen[w] = st.gen[w] || {}; st.gen[w][slot] = (st.gen[w][slot] || 0) + 1;
    const childId = budCarId(B.DEMO_ADDR, w, slot);
    budLike(parentCarId, childId, seed);
    // WorldCampaign._bud PROMOTION: a verb world grows the budded NN's heads
    const W0 = world(w), pk = B.CHAIN.getNNBrain(childId).kind;
    if (W0 && W0.promoteTo && W0.promoteTo > pk && pk === 2) { B.CHAIN.promoteBrain(childId, childId, seed >>> 0); persistBrain(childId); }
    const prev = bud(w, slot);
    st.buds[w][slot] = { exists: true, certified: false, races: 0, trials: 0, walk: seed >>> 0, graduated: 0, probes: 0,
      lineage: lineage || 0, retained: 0, sinceProbe: 0, lastRung: 0 };
    const log = { address: B.ADDR.worldCampaign, topics: [TOPICS.budded, padAddr(B.DEMO_ADDR), pad32(w)],
      args: [slot, childId, big(parentCarId), !!(prev && prev.exists)] };
    emit(log.address, log.topics, { args: log.args });
    return { status: '0x1', logs: [log] };
  }
  function wcTrain(w, slot, rungIdx, n) {
    w = num(w); slot = num(slot); rungIdx = num(rungIdx); n = num(n);
    if (n === 0 || n > TRAIN_CAP) throw new Error('TooManyRaces');
    const b = bud(w, slot); if (!b || !b.exists) throw new Error('NoBud');
    if (b.certified) throw new Error('BudIsCertified');
    const W = world(w); if (rungIdx >= W.rungs.length) throw new Error('BadWorld');
    const G = gateOf(W), grad = b.graduated || 0;
    if (G) {   // THE GATE: graduated rungs are locked; prerequisites must graduate first
      if ((grad >> rungIdx) & 1) throw new Error('RungGraduated');
      const pre = prereqOf(W, rungIdx); if ((grad & pre) !== pre) throw new Error('RungLocked');
      // THE STOP RULE: probe the rung every PROBE_DUE races (and before switching rungs)
      const since = b.sinceProbe || 0;
      if ((since !== 0 && (b.lastRung || 0) !== rungIdx) || since + n > PROBE_DUE) throw new Error('ProbeDue');
      b.sinceProbe = since + n; b.lastRung = rungIdx;
    }
    const id = budCarId(B.DEMO_ADDR, w, slot), kind = B.CHAIN.getNNBrain(id).kind, m = modeObj(W.mode);
    const grads = popcount(grad);
    for (let s = 0; s < n; s++) {
      const life = b.races + s;
      const drop = Math.floor(life * 8 / 10);
      let cfg = { training: true, epsPct: drop >= 75 ? 15 : 90 - drop, decay: true, raceEps: [], alphaPpm: kind === 0 ? TAB_ALPHA : NN_ALPHA,
        nnExtInputs: kind !== 0, seed: (b.walk + life * 137) >>> 0 };
      cfg = K().applyMode(cfg, m);
      let trk = W.rungs[rungIdx];
      const pe = retentionOf(W)[0];
      if (G && grads && G.rehearse && life % G.rehearse === G.rehearse - 1) {   // REHEARSAL 1 in rehearseEvery
        trk = W.rungs[kthBit(grad, Math.floor(life / G.rehearse) % grads)];
      } else if (pe && b.lineage && life % pe === 0) {   // LINEAGE REHEARSAL (WorldCampaign._priorTrack)
        trk = priorTrack(b.lineage, Math.floor(life / pe));
      }
      if (G && grads && kind !== 0 && G.alphaAfter) cfg.alphaPpm = G.alphaAfter;   // the halved alpha
      if (kind >= 3) cfg.nnTrainMask = W.trainMask || 0;
      race([id], trk, cfg);
    }
    b.races += n;
    persistBrain(id);
    return { status: '0x1' };
  }
  // ---- the probe-gated curriculum (WorldCampaign.probe / rungState) ----
  const gateOf = (W) => (W && W.gate && W.gate[0] > 0
    ? { probeRaces: W.gate[0], reviewRaces: W.gate[1], probeEps: W.gate[2], rehearse: W.gate[3], probeMult: W.gate[4], alphaAfter: W.gate[5] } : null);
  const prereqOf = (W, i) => (W.prereqs && W.prereqs.length ? W.prereqs[i] : (1 << i) - 1);
  const popcount = (x) => { let c = 0; for (; x; x &= x - 1) c++; return c; };
  const kthBit = (mask, k) => { for (let i = 0; ; i++) if ((mask >> i) & 1) { if (k === 0) return i; k--; } };
  const barTicks = (opt, mult) => Math.floor((opt * mult + 9999) / 10000);
  // cumulative skill (WorldCampaign.setRetention / setSources): [priorEvery, retainRaces], allowed sources
  const retentionOf = (W) => (W && W.retention ? W.retention : [0, 0]);
  const bitList = (m) => { const o = []; for (let i = 0; i < 64 && m; i++) if (Math.floor(m / 2 ** i) % 2) o.push(i); return o; };
  function priorTrack(lin, k) {   // the k-th lesson over every lineage world's rungs, worlds in id order
    const ws = bitList(lin).map(world);
    const tot = ws.reduce((a, W) => a + W.rungs.length, 0);
    k %= tot;
    for (const W of ws) { if (k < W.rungs.length) return W.rungs[k]; k -= W.rungs.length; }
  }
  const allMask = (W) => 2 ** W.rungs.length - 1;
  function trialOpen(W, b) {   // THE TRIAL LOCK
    if (!gateOf(W)) return true;
    if ((b.graduated || 0) !== allMask(W)) return false;
    return !retentionOf(W)[1] || bitList(b.lineage || 0).every(x => bitList(b.retained || 0).includes(x));
  }
  function lineageOf(W, b) {
    const r = retentionOf(W);
    return [big(b ? b.lineage || 0 : 0), big(b ? b.retained || 0 : 0), r[0], r[1], big((W && W.sources) || 0), b && W ? trialOpen(W, b) : !gateOf(W), b ? b.sinceProbe || 0 : 0];
  }
  /// WorldCampaign.retain: eval-only races on fresh draws of a lineage world's
  /// probe pools, each within that world's probe bar (capped at it).
  function wcRetain(w, slot, prior) {
    w = num(w); slot = num(slot); prior = num(prior);
    const b = bud(w, slot); if (!b || !b.exists) throw new Error('NoBud');
    const W = world(w), n = retentionOf(W)[1]; if (!n) throw new Error('NotGated');
    if (!bitList(b.lineage || 0).includes(prior)) throw new Error('BadWorld');
    const P = world(prior), PG = gateOf(P);
    const seedBase = Number(kec([['str', 'WC.retain'], ['addr', B.DEMO_ADDR], ['u32', w], ['u8', slot], ['u32', prior], ['u32', b.probes || 0]]) & 0xFFFFFFFFn);
    b.probes = (b.probes || 0) + 1;
    const id = budCarId(B.DEMO_ADDR, w, slot), kind = B.CHAIN.getNNBrain(id).kind, m = modeObj(P.mode);
    const steps = [], bars = [];
    let passed = true;
    for (let k = 0; k < n && passed; k++) {
      const pool = P.pools[(seedBase + k) % P.rungs.length], e = pool[(Math.floor(seedBase / 256) + k) % pool.length];
      const bar = barTicks(e.opt, PG.probeMult);
      let cfg = { raceEps: [PG.probeEps], maxTicks: bar, nnExtInputs: kind !== 0, seed: (seedBase + 7919 * (k + 1)) >>> 0 };
      cfg = K().applyMode(cfg, m);
      const res = race([id], e.id, cfg);
      const st = res.subjectFinished ? res.subjectSteps : 0;
      steps.push(st); bars.push(bar);
      passed = st !== 0 && st <= bar;
    }
    let recorded = false;
    if (passed && !b.certified && (b.graduated || 0) === allMask(W)) { b.retained = (b.retained || 0) + (bitList(b.retained || 0).includes(prior) ? 0 : 2 ** prior); recorded = true; }
    const log = { address: B.ADDR.worldCampaign, topics: [TOPICS.retain, padAddr(B.DEMO_ADDR), pad32(w)], args: [slot, prior, passed, recorded, steps, bars] };
    emit(log.address, log.topics, { args: log.args });
    return { status: '0x1', logs: [log] };
  }
  function rungState(W, b) {
    const grad = (b && b.graduated) || 0; let trainable = 0;
    for (let i = 0; i < W.rungs.length; i++) { const pre = prereqOf(W, i); if (!((grad >> i) & 1) && (grad & pre) === pre) trainable |= (1 << i); }
    return [big(grad), big(trainable), (b && b.probes) || 0];
  }
  function wcProbe(w, slot, rungIdx) {
    w = num(w); slot = num(slot); rungIdx = num(rungIdx);
    const b = bud(w, slot); if (!b || !b.exists) throw new Error('NoBud');
    const W = world(w), G = gateOf(W); if (!G) throw new Error('NotGated');
    if (rungIdx >= W.rungs.length) throw new Error('BadWorld');
    const seedBase = Number(kec([['str', 'WC.probe'], ['addr', B.DEMO_ADDR], ['u32', w], ['u8', slot], ['u256', rungIdx], ['u32', b.probes || 0]]) & 0xFFFFFFFFn);
    b.probes = (b.probes || 0) + 1;
    if ((b.lastRung || 0) === rungIdx) b.sinceProbe = 0;   // the stop rule: the rung was probed
    const grad = b.graduated || 0, others = grad & ~(1 << rungIdx), cnt = popcount(others);
    const total = G.probeRaces + (cnt ? G.reviewRaces : 0);
    const id = budCarId(B.DEMO_ADDR, w, slot), kind = B.CHAIN.getNNBrain(id).kind, m = modeObj(W.mode);
    const steps = [], bars = [];
    let passed = true;
    for (let k = 0; k < total && passed; k++) {
      let e, seed;
      if (k < G.probeRaces) { const pool = W.pools[rungIdx]; e = pool[(seedBase + k) % pool.length]; seed = (seedBase + k * 977) >>> 0; }
      else { const r = k - G.probeRaces, pool = W.pools[kthBit(others, (seedBase + r) % cnt)]; e = pool[(Math.floor(seedBase / 256) + r) % pool.length]; seed = (seedBase + 7919 * (r + 1)) >>> 0; }
      let cfg = { raceEps: [G.probeEps], maxTicks: W.maxTicks, nnExtInputs: kind !== 0, seed };
      cfg = K().applyMode(cfg, m);
      const res = race([id], e.id, cfg);
      const st = res.subjectFinished ? res.subjectSteps : 0, bar = barTicks(e.opt, G.probeMult);
      steps.push(st); bars.push(bar);
      passed = st !== 0 && st <= bar;
    }
    let graduated = false;
    if (passed && !b.certified && !((grad >> rungIdx) & 1)) {
      const pre = prereqOf(W, rungIdx);
      if ((grad & pre) === pre) { b.graduated = grad | (1 << rungIdx); graduated = true; }
    }
    const log = { address: B.ADDR.worldCampaign, topics: [TOPICS.probe, padAddr(B.DEMO_ADDR), pad32(w)], args: [slot, big(rungIdx), passed, graduated, steps, bars] };
    emit(log.address, log.topics, { args: log.args });
    return { status: '0x1', logs: [log] };
  }
  function wcTrial(w, slot) {
    w = num(w); slot = num(slot);
    const b = bud(w, slot); if (!b || !b.exists) throw new Error('NoBud');
    const W = world(w), m = modeObj(W.mode);
    if (!trialOpen(W, b)) throw new Error('TrialLocked');
    const id = budCarId(B.DEMO_ADDR, w, slot), kind = B.CHAIN.getNNBrain(id).kind;
    const ev = m.winCondition === 2;
    const seedBase = Number(kec([['str', 'WC.trial'], ['addr', B.DEMO_ADDR], ['u32', w], ['u8', slot], ['u32', b.trials]]) & 0xFFFFFFFFn);
    let total = 0, within = 0, run = 0;
    const pool = W.trialPool || [];
    for (let r = 0; r < TRIAL_RACES; r++) {
      if (pool.length && r - within > TRIAL_RACES - W.trialNeed) break;   // certification impossible: stop (gas)
      run = r + 1;
      let cfg = { raceEps: [TRIAL_EPS], maxTicks: W.maxTicks, nnExtInputs: kind !== 0, seed: (seedBase + r * 977) >>> 0 };
      cfg = K().applyMode(cfg, m);
      const e = pool.length ? pool[(seedBase + r) % pool.length] : null;   // POOLED: race r on draw (seedBase + r)
      const res = race([id], e ? e.id : W.trial, cfg);
      const score = ev ? eventTally(res, m.winEventClass) : (res.subjectFinished ? res.subjectSteps : W.dnf);
      total += score;
      // POOLED: racing -> within the draw's bar; EVENT_COUNT (W5/W6, 2026-10-03) -> events >= the minimum (trialMult)
      if (e && (ev ? score >= W.trialMult : res.subjectFinished && res.subjectSteps <= barTicks(e.opt, W.trialMult))) within++;
    }
    const mean = Math.floor(total * 10 / (pool.length ? run : TRIAL_RACES));
    b.trials++;
    const cert = pool.length ? within >= W.trialNeed : (ev ? mean >= W.bar : mean <= W.bar);
    if (cert) b.certified = true;
    const log = { address: B.ADDR.worldCampaign, topics: [TOPICS.trial, padAddr(B.DEMO_ADDR), pad32(w)], args: [slot, mean, cert] };
    emit(log.address, log.topics, { args: log.args });
    return { status: '0x1', logs: [log] };
  }
  // ---- MirrorChapter ----
  const chapter = (c) => CD().chapters[num(c) - 1];
  function mcProg(c, w, slot) {
    const st = E.mc || (E.mc = {});
    const g = ((wcState().gen[w] || {})[slot]) || 0;
    const k = `${c}:${w}:${slot}:${g}`;
    return st[k] || (st[k] = { races: 0, passed: false });
  }
  function mcTrain(c, w, slot, pairIdx, n) {
    c = num(c); w = num(w); slot = num(slot); pairIdx = num(pairIdx); n = num(n);
    const ch = chapter(c); if (!ch || !ch.live) throw new Error('BadChapter');
    if (w !== ch.world) throw new Error('WrongWorld');
    if (n === 0 || n > TRAIN_CAP) throw new Error('TooManyRaces');
    if (pairIdx + 1 >= ch.pairsA.length) throw new Error('BadPair');
    const b = bud(w, slot); if (!b || !b.exists) throw new Error('NoBud');
    if (gateOf(world(w))) throw new Error('GatedWorld');   // M5 retired on gated worlds (2026-10-02)
    if (b.certified) throw new Error('BudIsCertified');
    const pr = mcProg(c, w, slot), id = budCarId(B.DEMO_ADDR, w, slot), kind = B.CHAIN.getNNBrain(id).kind;
    const walk = Number(kec([['str', 'MC.walk'], ['addr', B.DEMO_ADDR], ['u32', c], ['u32', w], ['u8', slot], ['u32', (wcState().gen[w] || {})[slot] || 0]]) & 0xFFFFFFFFn);
    for (let s = 0; s < n; s++) {
      const g = pr.races + s, arc = b.races + g;
      const drop = Math.floor(arc * 8 / 10);
      const cfg = { training: true, epsPct: drop >= 75 ? 15 : 90 - drop, decay: true, raceEps: [], alphaPpm: kind === 0 ? TAB_ALPHA : NN_ALPHA,
        nnExtInputs: true, seed: (walk + arc * 137) >>> 0 };
      race([id], (Math.floor(g / MC_CARD_BLOCK) & 1) ? ch.pairsB[pairIdx] : ch.pairsA[pairIdx], cfg);
    }
    pr.races += n;
    persistBrain(id);
    return { status: '0x1' };
  }
  function mcExam(id, trackId) {
    let total = 0;
    for (let r = 0; r < MC_EXAM_RACES; r++) {
      const res = race([id], trackId, { raceEps: [MC_EXAM_EPS], nnExtInputs: true, seed: 70000 + r * 977 });
      total += res.subjectFinished ? res.subjectSteps : MC_EXAM_DNF;
    }
    return Math.floor(total * 10 / MC_EXAM_RACES);
  }
  function mcPass(c, w, slot) {
    c = num(c); w = num(w); slot = num(slot);
    const ch = chapter(c); if (!ch || !ch.live) throw new Error('BadChapter');
    if (w !== ch.world) throw new Error('WrongWorld');
    const b = bud(w, slot); if (!b || !b.exists) throw new Error('NoBud');
    const id = budCarId(B.DEMO_ADDR, w, slot), ev = ch.pairsA.length - 1;
    const a = mcExam(id, ch.pairsA[ev]), bb = mcExam(id, ch.pairsB[ev]);
    const passed = a <= ch.bar && bb <= ch.bar;
    if (passed) mcProg(c, w, slot).passed = true;
    const log = { address: B.ADDR.mirrorChapter, topics: [TOPICS.chapterPassed, padAddr(B.DEMO_ADDR), pad32(c), pad32(w)], args: [slot, a, bb, passed] };
    emit(log.address, log.topics, { args: log.args });
    return { status: '0x1', logs: [log] };
  }
  // ---- WorldLoops ----
  const WL_GHOST = { 1: 0x57A00001, 2: 0x57A00002, 3: 0x57A00001, 4: 0x57A00001 };   // mirrors scripts/register-local-loops.sh
  function wl() {
    const L = E.wl || (E.wl = { claimed: {}, used: {}, commit: null, wins: 0, losses: 0 });
    if (!L.used) { L.used = {}; delete L.tries; delete L.paid; }   // a pre-2026-10-03 demo profile
    if (L.commit && !L.commit.ghostId) L.commit = null;          // an old commit-reveal commit: dropped
    return L;
  }
  function wg() { const L = wl(); return L.dw || (L.dw = { commit: null, used: {} }); }
  function bhSalt() { if (!E.bhSalt) E.bhSalt = String(B.rnd32()); return big(E.bhSalt); }
  /// blockhash(n) as seen from a tx mined in block `cur` (EVM rule: only the
  /// 256 most recent blocks, never the current or a future one).
  function demoBlockhash(n, cur) {
    if (n >= cur || cur - n > 256) return 0n;
    return kec([['str', 'demo-blockhash'], ['u256', bhSalt()], ['u256', n]]);
  }
  const today = () => Math.floor(B.nowSec() / 86400);
  // ---- WorldDailyMaze (dailies v2): one roll per (roller, world, day) ----
  // ENGINE.worldMaze is the byte-exact WorldMazeGen / ClassMaze / previewSeed
  // port; rolled tracks get demo TrackManager ids from DM_TRACK_BASE.
  const DM_TRACK_BASE = 600000;
  const DSEL2 = {
    rollDaily: 'd6e17588', dailyGhostOf: '498dae0a', dailyMaze: 'b62b6491', ghostClaimed: 'f724d6b2', dailyPaid: '331bfbcc',
    snapshot: '725e93b2', ghostCar: '6063e005', tierPayoutFor: 'a8bc1b42', wlMazeSpec: '4dbcc552',
    wdmDailyOf: 'ee4804c4', wdmAliasOf: 'a2a923e0', wdmPreviewSeed: 'ab2c1e24',
  };
  // ---- the GHOST WAGERS (WorldLoops; owner rulings 2026-09-29 + 2026-10-03):
  // the DAILY wager (commitDailyWager / settleDailyWager: today's maze vs the
  // daily ghost) and the TRIAL-TRACK wager (challengeWorldGhost /
  // settleWorldGhost: the trial track vs the world ghost), ONE model: stake
  // 1..dailyReward burned at commit + a FUTURE block; settle (permissionless)
  // races with seed keccak(blockhash(target), player, world, day[, "T"]); WIN
  // mints 2 x stake, LOSS nothing; one try per wallet per world per day each;
  // an aged-out target (> 256 blocks) is FORFEITED, never re-armed. The demo
  // simulates the chain's blocks: every tx mines one (E.block),
  // eth_blockNumber / evm_mine are answered below, and blockhash(n) is a demo
  // RNG: keccak("demo-blockhash", E.bhSalt, n), with E.bhSalt drawn once per
  // demo profile — unknowable until n is "mined", exactly like the real
  // thing, and 0 once n is > 256 blocks old.
  const WAGER = {
    commit: '26b622d1', settle: 'b5e0b97b', wagers: '8115d867', wagered: 'a3734eca',
    maxStake: '2a91fa93', burnedTotal: '6ec34438', mintedTotal: '9d7d4b68',
    tCommitted: '0xc6eb207d139abbad3bb14709e2aba274cdd664bd1398c8f9b33e6169a71c8056',
    tSettled: '0x3556020012ceeb7a9837d66fb1e85d17f8f14cbeeb271a2b08859a22410c243b',   // DailyWagerSettled(address,uint32,uint32,uint256,bool,uint256,uint32,bool)
  };
  const WAGER_MIN_STAKE = 1, WAGER_WIN_MULT = 2, GHOST_SETTLE_DELAY = 4;
  const wagerMaxStake = () => WL_DAILY_REWARD;   // the max stake IS the daily reward
  function dm() { return E.dm || (E.dm = { rolls: {}, tracks: {} }); }
  const roller = (space) => (space === 1 ? B.ADDR.worldLoops : B.ADDR.communityLoops);
  /// WorldDailyMaze.roll: best of 6 candidates, stored once per day.
  function rollMaze(space, dw, spec) {
    const d = today(), key = `${space}:${dw}:${d}`, D = dm();
    if (D.rolls[key]) return D.rolls[key];
    const r = ENGINE.worldMaze.roll(space, dw, d, spec);
    let out = { ok: false, trackId: 0, alias: 0 };
    if (r.ok) {
      const id = DM_TRACK_BASE + Object.keys(D.tracks).length;
      D.tracks[id] = { w: r.w, h: r.h, tiles: Array.from(r.tiles, x => x.toString(16).padStart(2, '0')).join('') };
      out = { ok: true, trackId: id, alias: r.aliasPct };
    }
    D.rolls[key] = out;
    return out;
  }
  const specOf = (t) => ENGINE.worldMaze.specObj(t || []);
  /// Today's daily track: the rolled maze, else the legacy rung rotation.
  function dailyTrackOf(space, dw, spec, rungs, d) {
    if (spec && spec.w) { const r = rollMaze(space, dw, spec); if (r.ok) return { track: r.trackId, maxTicks: spec.maxTicks }; }
    return { track: rungs[d % rungs.length], maxTicks: 0 };
  }
  /// DailyRaceLib: raceCfg + score (contact on, Lane Blotto, eps 4 vs 3, both duel brains frozen).
  function dailyRace(ids, track, maxTicks, seed, m) {
    const g = ids.length > 1;
    const anyNN = ids.some(id => B.CHAIN.getNNBrain(big(id)).kind !== 0);
    const cfg = g ? { raceEps: [4, 3], duelGame: 1, noLearnMask: 3, maxTicks, nnExtInputs: anyNN, seed }
      : { raceEps: [4], maxTicks, nnExtInputs: anyNN, seed };
    const res = race(ids, track, K().applyMode(cfg, m));
    let achieved, beat = false;
    if (m.winCondition === 2) { const mine = eventTallyOf(res, m.winEventClass, 0), theirs = eventTallyOf(res, m.winEventClass, 1); achieved = mine !== 0; beat = g && (mine > theirs || (m.winEventClass === 3 && mine === theirs && mine !== 0 && res.subjectRank === 0)); }   // DailyRaceLib.score (delivery: done-first tie-break)
    else if (m.winCondition === 1) { achieved = res.subjectFinished; beat = g && res.subjectRank === 0; }
    else { achieved = res.subjectFinished; beat = g && res.subjectFinished && res.subjectRank === 0; }
    return { res, achieved, beat };
  }
  function eventTallyOf(res, cls, idx) {
    const lr = res.lastRace, v = cls === 3 ? lr.delivers : lr.harvests;
    return v && v.length > idx ? v[idx] : 0;
  }
  const wlSpec = (w) => (world(w) && world(w).daily ? specOf(world(w).daily) : specOf([]));
  /// WorldLoops.dailyTarget (2026-10-04): racing = a time multiple in bps of the
  /// day's optimal time (CurriculumLib.optimalTicks), EVENT_COUNT = an event
  /// minimum; 0 = the legacy objective. From the dumped content (DailySpecs).
  const wlTarget = (w) => Number((world(w) && world(w).dailyTarget) || 0);
  /// WorldLoops._optPlus1 cache (the day's optimal ticks, computed at the first timed claim)
  function wlOpt(w, d, track) {
    const L = wl(); L.opt = L.opt || {};
    const k = `${d}:${w}`;
    if (L.opt[k] === undefined) {
      const t = trackInfo(track);
      L.opt[k] = Math.min(0xFFFE, ENGINE.worldMaze.curriculumOptimalTicks(t.w, t.h, t.tiles, t.starts));
    }
    return L.opt[k];
  }
  /// WorldLoops.dailyTargetOf (0 = not computed yet)
  function wlTargetOf(w, d, mult) {
    const L = wl(), o = L.opt && L.opt[`${d}:${w}`];
    if (o === undefined) return 0;
    return Math.min(0xFFFE, Math.floor((o * mult + 9999) / 10000));
  }
  const wlDailyGhostOf = (w) => big(WL_GHOST[num(w)] || 0);   // registerDailyGhost unset -> the wager ghost
  function wlDaily(w, slot) {
    w = num(w); slot = num(slot);
    if (!world(w)) throw new Error('DailyClosed');
    const b = bud(w, slot); if (!b || !b.exists) throw new Error('NoBud');
    const W = world(w), m = modeObj(W.mode), d = today();
    const { track, maxTicks } = dailyTrackOf(1, w, wlSpec(w), W.rungs, d);
    const id = budCarId(B.DEMO_ADDR, w, slot);
    const seed = Number(kec([['str', 'WL.daily'], ['u32', w], ['u32', d], ['u256', track]]) & 0xFFFFFFFFn);
    // the SOLO daily (owner ruling 2026-09-29: the ghost race is the wager)
    const r0 = dailyRace([id], track, maxTicks, seed, m), res = r0.res;
    let achieved = r0.achieved;
    const logs = [];
    // the skill target (WorldLoops.dailyTarget): an event minimum, or a finish within the day's target ticks
    const tg = wlTarget(w);
    if (tg) {
      if (m.winCondition === 2) achieved = eventTallyOf(res, m.winEventClass, 0) >= tg;
      else {
        wlOpt(w, d, track);
        const tgt = wlTargetOf(w, d, tg);
        const tl = { address: B.ADDR.worldLoops, topics: [TOPICS.dailyTimed, padAddr(B.DEMO_ADDR), pad32(w)], args: [d, achieved ? res.subjectSteps : 0, tgt] };
        emit(tl.address, tl.topics, { args: tl.args });
        logs.push(tl);
        achieved = achieved && res.subjectSteps <= tgt;
      }
    }
    if (achieved) recordDailyFinisher(id, B.DEMO_ADDR);
    const ck = `${d}:${w}`, L = wl();
    let pay = 0;
    if (achieved && !L.claimed[ck]) { L.claimed[ck] = true; pay = WL_DAILY_REWARD; }
    if (pay) B.bytes = B.bytes + pay;
    const log = { address: B.ADDR.worldLoops, topics: [TOPICS.dailyRun, padAddr(B.DEMO_ADDR), pad32(w)], args: [slot, d, big(track), achieved, res.subjectSteps, pay !== 0] };
    emit(log.address, log.topics, { args: log.args });
    logs.push(log);
    return { status: '0x1', logs };
  }
  /// WorldLoops._stakeBud + _commit (both wagers): the stake bound (1..the
  /// daily reward), burn, exact-clone the bud (movement + duel) into the frozen
  /// car, fix target = commit block + 4.
  function wagerCommit(w, slot, stake, frozenTag, ghost, track, maxTicks, d) {
    if (slot >= WC_SLOTS) throw new Error('BadSlot');
    if (stake < WAGER_MIN_STAKE || stake > wagerMaxStake()) throw new Error('BadStake');
    const b = bud(w, slot); if (!b || !b.exists) throw new Error('NoBud');
    if (B.bytes < stake) throw new Error('ERC20: burn amount exceeds balance');
    B.bytes = B.bytes - stake;                              // BURNED (a BYTES sink)
    wg().burned = (wg().burned || 0) + stake;
    const budId = budCarId(B.DEMO_ADDR, w, slot);
    const frozenId = frozenTag === 'WL.dwager' ? kec([['str', 'WL.dwager'], ['addr', B.DEMO_ADDR], ['u16', 1]]) : kec([['str', 'WL.frozen'], ['addr', B.DEMO_ADDR]]);
    B.CHAIN.setBrainKind(frozenId, B.CHAIN.getNNBrain(budId).kind, d);
    B.CHAIN.breedBrains(budId, budId, frozenId, d, 0, 100);   // exact clone: movement + duel
    const target = E.block + 1 + GHOST_SETTLE_DELAY;          // this tx mines block E.block + 1
    return { worldId: w, day: d, targetBlock: target, maxTicks: maxTicks || 0, stake, ghostId: ghost.toString(), frozenId: frozenId.toString(),
      track: num(track), slot };
  }
  /// WorldLoops._settle: an aged-out target forfeits; else the DailyRaceLib race, a win pays 2 x stake.
  function wagerSettle(c, tag) {
    const cur = E.block + 1;                                  // this tx's block
    if (cur <= c.targetBlock) throw new Error('SeedNotReady');
    const bh = demoBlockhash(c.targetBlock, cur);
    if (bh === 0n) return { won: false, payout: 0, seed: 0, expired: true };
    const parts = [['u256', bh], ['addr', B.DEMO_ADDR], ['u32', c.worldId], ['u32', c.day]];
    if (tag) parts.push(['str', tag]);
    const seed = Number(kec(parts) & 0xFFFFFFFFn);
    const W = world(c.worldId), m = modeObj(W.mode);
    const { beat } = dailyRace([big(c.frozenId), big(c.ghostId)], c.track, c.maxTicks, seed, m);
    const payout = beat ? c.stake * WAGER_WIN_MULT : 0;
    if (payout) { wg().minted = (wg().minted || 0) + payout; B.bytes = B.bytes + payout; }
    return { won: beat, payout, seed, expired: false };
  }
  /// WorldLoops.commitDailyWager: the day's one DAILY attempt on the world.
  function wlCommitWager(w, slot, stake) {
    w = num(w); slot = num(slot); stake = num(stake);
    const W = world(w); if (!W) throw new Error('DailyClosed');
    const ghost = wlDailyGhostOf(w); if (!ghost) throw new Error('NoGhost');
    const d = today(), uk = `${d}:${w}`;
    if (wg().commit) throw new Error('GhostPending');
    if (wg().used[uk]) throw new Error('WagerUsed');
    const { track, maxTicks } = dailyTrackOf(1, w, wlSpec(w), W.rungs, d);
    const c = wagerCommit(w, slot, stake, 'WL.dwager', ghost, track, maxTicks, d);
    wg().used[uk] = true;
    wg().commit = c;
    const log = { address: B.ADDR.worldLoops, topics: [WAGER.tCommitted, padAddr(B.DEMO_ADDR), pad32(w)], args: [d, slot, big(stake), ghost, big(c.targetBlock)] };
    emit(log.address, log.topics, { args: log.args });
    return { status: '0x1', logs: [log] };
  }
  /// WorldLoops.settleDailyWager(player): permissionless; forfeits an aged-out target.
  function wlSettleWager(player) {
    const c = wg().commit;
    if (!c || lc(player) !== lc(B.DEMO_ADDR)) throw new Error('NoGhostCommit');
    const r = wagerSettle(c, '');
    if (r.won) wl().wins++; else wl().losses++;
    wg().commit = null;
    wg().last = Object.assign({ worldId: c.worldId, day: c.day, stake: c.stake, track: c.track, slot: c.slot }, r);
    const lg = { address: B.ADDR.worldLoops, topics: [WAGER.tSettled, padAddr(B.DEMO_ADDR), pad32(c.worldId)],
      args: [c.day, big(c.stake), r.won, big(r.payout), r.seed, r.expired] };
    emit(lg.address, lg.topics, { args: lg.args });
    return { status: '0x1', logs: [lg] };
  }
  /// WorldLoops.challengeWorldGhost: the day's one TRIAL-TRACK attempt on the world.
  function wlChallenge(w, slot, stake) {
    w = num(w); slot = num(slot); stake = num(stake);
    if (!WL_GHOST[w]) throw new Error('NoGhost');
    const W = world(w), d = today(), uk = `${d}:${w}`;
    if (wl().commit) throw new Error('GhostPending');
    if (wl().used[uk]) throw new Error('WagerUsed');
    const ghost = big(WL_GHOST[w]);
    const c = wagerCommit(w, slot, stake, 'WL.frozen', ghost, W.trial, W.maxTicks, d);   // worldInfo.trialTrack / trialMaxTicks
    wl().used[uk] = true;
    wl().commit = c;
    const log = { address: B.ADDR.worldLoops, topics: [TOPICS.ghostCommitted, padAddr(B.DEMO_ADDR), pad32(w)], args: [d, slot, big(stake), ghost, big(c.targetBlock)] };
    emit(log.address, log.topics, { args: log.args });
    return { status: '0x1', logs: [log] };
  }
  /// WorldLoops.settleWorldGhost(player): permissionless, as the daily.
  function wlSettle(player) {
    const c = wl().commit;
    if (!c || lc(player) !== lc(B.DEMO_ADDR)) throw new Error('NoGhostCommit');
    const r = wagerSettle(c, 'T');
    if (r.won) wl().wins++; else wl().losses++;
    wl().commit = null;
    const log = { address: B.ADDR.worldLoops, topics: [TOPICS.ghostSettled, padAddr(B.DEMO_ADDR), pad32(c.worldId)],
      args: [c.day, big(c.stake), r.won, big(r.payout), r.seed, r.expired] };
    emit(log.address, log.topics, { args: log.args });
    return { status: '0x1', logs: [log] };
  }
  const wagerTuple = (c) => c ? [true, c.worldId, c.day, big(c.targetBlock), c.maxTicks, big(c.stake), big(c.ghostId), big(c.frozenId), big(c.track)]
    : [false, 0, 0, 0n, 0, 0n, 0n, 0n, 0n];

  CALL_HANDLERS.push((to, sel, types, args) => {
    const A = B.ADDR;
    if (sel === WSEL.getTrack && (to === A.trackManager) && (CD().tracks[String(num(args[0]))] || dm().tracks[String(num(args[0]))] || (E.ft && E.ft.tracks[String(num(args[0]))]))) {
      const ct = B.CHAIN.getTrack(trk(args[0]));
      return [ct.w, ct.h, ct.fastest, Uint8Array.from(ct.tiles), Uint8Array.from(ct.progress), Uint8Array.from(ct.starts)];
    }
    if (to === A.worldDailyMaze) {
      const key = (r) => `${lc(r) === lc(A.worldLoops) ? 1 : 2}:${num(args[1])}:${num(args[2])}`;
      if (sel === DSEL2.wdmDailyOf) { const r = dm().rolls[key(args[0])]; return r ? [true, r.ok, big(r.trackId)] : [false, false, 0n]; }
      if (sel === DSEL2.wdmAliasOf) { const r = dm().rolls[key(args[0])]; return [r ? r.alias : 0]; }
      return undefined;
    }
    if (to === A.engine && sel === WSEL.brainKind) {
      const k = B.CHAIN.getNNBrain(big(args[0])).kind;
      return [k];
    }
    if (to === A.worldCampaign) {
      switch (sel) {
        case WSEL.wcWorldCount: return [CD().worlds.length];
        case WSEL.wcBudFee: return [big(BUD_FEE)];
        case WSEL.wcWorldInfo: { const W = world(args[0]); if (!W) return [[], 0n, false, false, 0, 0, 0]; return [W.rungs.map(big), big(W.trial), W.rootable, W.live, W.bar, W.dnf, W.maxTicks]; }
        case WSEL.wcWorldMode: { const W = world(args[0]); const m = W ? W.mode.slice() : [0, 0, 0, false, 0, 0, 0, false, 0, 0, false, '0x', false, 0, false, 0]; m[11] = hexBytes(m[11]); return [m]; }
        case WSEL.wcWorldRules: return [1];
        case WSEL.wcBudInfo: {
          const b = lc(args[0]) === lc(B.DEMO_ADDR) ? bud(num(args[1]), num(args[2])) : botBud(args[0], num(args[1]), num(args[2]));
          return [!!(b && b.exists), !!(b && b.certified), b ? b.races : 0, b ? b.trials : 0, budCarId(args[0], num(args[1]), num(args[2]))];
        }
        case WSEL.wcBudGeneration: return [((wcState().gen[num(args[1])] || {})[num(args[2])]) || 0];
        case WSEL.wcBudCarId: return [budCarId(args[0], num(args[1]), num(args[2]))];
        case WSEL.wcGateInfo: {
          const W = world(args[0]); if (!W) return [[0, 0, 0, 0, 0, 0], 0n, 0, 0, 0, 0];
          return [W.gate ? W.gate.slice() : [0, 0, 0, 0, 0, 0], big((W.trialPool || []).length), W.trialMult || 0, W.trialNeed || 0, W.promoteTo || 0, W.trainMask || 0];
        }
        case WSEL.wcRungState: {
          const W = world(args[1]); const b = lc(args[0]) === lc(B.DEMO_ADDR) ? bud(num(args[1]), num(args[2])) : null;
          return W ? rungState(W, b) : [0n, 0n, 0];
        }
        case WSEL.wcProbePoolOf: { const W = world(args[0]); const p = W && W.pools ? W.pools[num(args[1])] || [] : []; return [p.map(e => (big(e.id) << 16n) | big(e.opt))]; }
        case WSEL.wcTrialPoolOf: { const W = world(args[0]); return [((W && W.trialPool) || []).map(e => (big(e.id) << 16n) | big(e.opt))]; }
        case WSEL.wcPrereqsOf: { const W = world(args[0]); return [W ? W.rungs.map((_, i) => big(prereqOf(W, i))) : []]; }
        case WSEL.wcLineageOf: {
          const W = world(args[1]); const b = lc(args[0]) === lc(B.DEMO_ADDR) ? bud(num(args[1]), num(args[2])) : null;
          return lineageOf(W, b && b.exists ? b : null);
        }
      }
    }
    if (to === A.mirrorChapter) {
      switch (sel) {
        case WSEL.mcCount: return [CD().chapters.length];
        case WSEL.mcInfo: { const c = chapter(args[0]); return c ? [c.pairsA.map(big), c.pairsB.map(big), c.bar, c.live, big(c.pairsA.length - 1)] : [[], [], 0, false, 0n]; }
        case WSEL.mcWorld: { const c = chapter(args[0]); return [c ? c.world : 0]; }
        case WSEL.mcRaces: return [mcProg(num(args[1]), num(args[2]), num(args[3])).races];
        case WSEL.mcPassed: return [mcProg(num(args[1]), num(args[2]), num(args[3])).passed];
      }
    }
    if (to === A.worldLoops) {
      switch (sel) {
        case WSEL.wlToday: return [today()];
        case WSEL.wlDailyLive: return [!!world(args[0])];
        case WSEL.wlDailyReward: return [world(args[0]) ? big(WL_DAILY_REWARD) : 0n];
        case WSEL.wlDailyClaimed: return [!!wl().claimed[`${num(args[0])}:${num(args[1])}`]];
        case WSEL.wlDailyTarget: return [wlTarget(args[0])];
        case WSEL.wlDailyTargetOf: return [wlTargetOf(num(args[0]), num(args[1]), num(args[2]))];
        case WSEL.wlGhostLive: return [!!WL_GHOST[num(args[0])]];
        case WSEL.wlGhost: return [big(WL_GHOST[num(args[0])] || 0)];
        case WSEL.wlGhostCommits: return wagerTuple(lc(args[0]) === lc(B.DEMO_ADDR) ? wl().commit : null);
        case WSEL.wlGhostWagered: return [!!wl().used[`${num(args[0])}:${num(args[1])}`] && lc(args[2]) === lc(B.DEMO_ADDR)];
        case DSEL2.wlMazeSpec: return [ENGINE.worldMaze.specTuple(wlSpec(args[0]))];
        case DSEL2.dailyGhostOf: return [wlDailyGhostOf(args[0])];
        case DSEL2.dailyMaze: return [A.worldDailyMaze];
        case WAGER.maxStake: return [world(args[0]) ? big(wagerMaxStake()) : 0n];
        case WAGER.burnedTotal: return [big(wg().burned || 0)];
        case WAGER.mintedTotal: return [big(wg().minted || 0)];
        case WAGER.wagered: return [!!wg().used[`${num(args[0])}:${num(args[1])}`] && lc(args[2]) === lc(B.DEMO_ADDR)];
        case WAGER.wagers: return wagerTuple(lc(args[0]) === lc(B.DEMO_ADDR) ? wg().commit : null);
      }
    }
    return undefined;
  });
  SEND_HANDLERS.push((to, sel, types, args) => {
    const A = B.ADDR;
    if (to === A.worldCampaign) {
      switch (sel) {
        case WSEL.wcBudFromPet: {
          const w = num(args[0]);
          if (!B.isMyToken(args[2])) throw new Error('NotYourPet');
          if (!world(w) || !world(w).rootable) throw new Error('BadWorld');
          ensurePetBrain(args[2]);
          return wcBud(w, args[1], big(args[2]), num(args[3]), true);
        }
        case WSEL.wcBudFromBud: {
          const src = bud(num(args[2]), num(args[3]));
          if (!src || !src.exists) throw new Error('NoBud');
          if (!src.certified) throw new Error('SourceNotCertified');
          const W0 = world(args[0]), sw = num(args[2]);
          if (W0 && W0.sources && !bitList(W0.sources).includes(sw)) throw new Error('SourceNotAllowed');
          const lin = (src.lineage || 0) + (gateOf(world(sw)) && !bitList(src.lineage || 0).includes(sw) ? 2 ** sw : 0);
          return wcBud(args[0], args[1], budCarId(B.DEMO_ADDR, sw, num(args[3])), num(args[4]), false, lin);
        }
        case WSEL.wcDeleteBud: { const b = bud(num(args[0]), num(args[1])); if (!b || !b.exists) throw new Error('NoBud'); delete wcState().buds[num(args[0])][num(args[1])]; return { status: '0x1' }; }
        case WSEL.wcTrain: return wcTrain(args[0], args[1], args[2], args[3]);
        case WSEL.wcTrial: return wcTrial(args[0], args[1]);
        case WSEL.wcProbe: return wcProbe(args[0], args[1], args[2]);
        case WSEL.wcRetain: return wcRetain(args[0], args[1], args[2]);
      }
    }
    if (to === A.mirrorChapter) {
      if (sel === WSEL.mcTrain) return mcTrain(args[0], args[1], args[2], args[3], args[4]);
      if (sel === WSEL.mcPass) return mcPass(args[0], args[1], args[2]);
    }
    if (to === A.worldLoops) {
      if (sel === WSEL.wlClaimDaily) return wlDaily(args[0], args[1]);
      if (sel === DSEL2.rollDaily) { const sp = wlSpec(args[0]); if (!sp.w) throw new Error('NoDailyMaze'); rollMaze(1, num(args[0]), sp); return { status: '0x1' }; }
      if (sel === WSEL.wlChallenge) return wlChallenge(args[0], args[1], args[2]);
      if (sel === WSEL.wlSettle) return wlSettle(args[0]);
      if (sel === WAGER.commit) return wlCommitWager(args[0], args[1], args[2]);
      if (sel === WAGER.settle) return wlSettleWager(args[0]);
    }
    return undefined;
  });
  LOG_ADDRS.push('demo-wc', 'demo-mc', 'demo-wl');

  // ================================================== phase 3: community
  // CDT / BYTES ERC-20 surface (practice CDT ledger in wei; BYTES = the demo's
  // whole-unit S.bytes), Workshop.publisherOf, WorldRegistry, CommunityCampaign
  // and CommunityLoops.
  const CSEL3 = {
    wrCount: '7bb66481', wrSpec: '24336b5a', wrKind: '412da568', wrMode: '755d5905', wrRules: 'a4958b4d',
    wrDailies: '7748b9b2', wrDailiesWorld: '149a72ad', wrAdvantage: 'd5bd28f0', wrTrialOf: '5d5f8088',
    // DailiesTerms += targetMultBps, lbShareBps, lbTopN (2026-09-29): new tuple -> new selectors
    // registerEntryWorldFull is GONE (owner ruling 2026-10-03: entries have no dailies of their own)
    wrRegisterFull: '9ad48fcb', wrRegisterOpenFull: '68d626ac', wrRegisterEntry: 'ca33f79b', wrFamilyTracks: '41d633e1',
    ccBudInfo: 'ee987db1', ccBudDetail: '5818455b', ccBudFromPet: 'd382f0c3', ccBudFromBud: '80b25727',
    ccBudFromCampaignBud: '88a089bd', ccDelete: '80012326', ccTrain: 'e540548b', ccTrial: '72b6c4e3',
    ccCommitGhost: '70d4e704', ccSettleGhost: '3e221cee', ccWorldTrainingRaces: 'ba5fc7ce', ccBudCarId: '40d95903',
    // the probe-gated curriculum on community / entry worlds (owner ruling 2026-10-03 B)
    ccArm: 'd02228dc', ccProbe: '43bd1609', ccCurriculumOf: '4d7606a2', ccProbePoolOf: '9bd0d15c', ccRungState: '345636b0',
    clInfo: '5aecf80c', clFund: '2db75d40', clClaimDaily: '0fa4de56', clClaimOwner: '414dcfdb',
    clDailyClaimed: '345f700d', clDayBudget: 'ee15804b', clDayOpened: '05faf844', clToday: 'b74e452b',
    // challenge daily + creator options (2026-09-29)
    clChallenge: '345afc6e', clLbClaim: '9371ec55', clLbSweep: 'b01ba9f2', clLbOf: 'dddf964d', clLbShare: '164bcf85',
    clLbKey: 'a1c5e15e', clLbClaimed: '752be16c', clTarget: '90e6a7e3',
    wsPublisherOf: 'b3835ba0',
  };
  const LB_CLAIM_DAYS = 7;   // CommunityLoops.LB_CLAIM_DAYS
  const T3 = {
    ccBudded: '0xd8338aa35c769316c0679e2a70071dd21d978674a63fdc3fa710eed3face6ced',
    ccTrial: '0x5078e59b17c7cdd1e20bfa790e59af21c9ef36129bfb58dee06d089aee2938c8',
    clDailyRun: '0x56954f98955735182a6a9b3efa5d6e497896ba8401ab94122f8bff2e92261ba1',
    clDailyTimed: '0x55bdc7295087450f4d5079e8d4248e14adfee5697a043f1149c00200dd97f6e5', // DailyTimed(address,uint32,uint32,uint16,uint16)
    ghostTrial: '0x8efa75050650c4ae213ce97f86b6515ec8754c42d9ef8ed1553104a4f46c15f8',
  };
  const CDT_START = 100n * 10n ** 18n;
  function erc() { if (!E.erc) E.erc = { cdt: {}, bytes: {} }; if (E.cdtBal === undefined) E.cdtBal = CDT_START; return E.erc; }
  const assetKey = (a) => (num(a) === 1 ? 'bytes' : 'cdt');
  function balOf(asset) { erc(); return assetKey(asset) === 'bytes' ? big(B.bytes) : big(E.cdtBal); }
  function addBal(asset, delta) { erc(); if (assetKey(asset) === 'bytes') B.bytes = Number(big(B.bytes) + big(delta)); else E.cdtBal = big(E.cdtBal) + big(delta); }
  /// transferFrom(me -> contract) with allowance + balance checks (SafeERC20).
  function pullErc(asset, spender, amount) {
    amount = big(amount); if (amount === 0n) return 0n;
    const al = erc()[assetKey(asset)];
    if (big(al[spender] || 0) < amount) throw new Error('ERC20: insufficient allowance (approve first)');
    if (balOf(asset) < amount) throw new Error('ERC20: insufficient balance');
    al[spender] = (big(al[spender] || 0) - amount).toString();
    addBal(asset, -amount);
    return amount;
  }
  // ---- WorldRegistry ----
  function reg() { return E.reg || (E.reg = { worlds: [], dailies: {} }); }
  const rw = (id) => reg().worlds[num(id) - 1];
  function publisherOf(trackId) {
    const t = num(trackId); if (t < 800 || t >= 900) return [ZERO, 0n, false];
    const e = B.workshop()[t - 800]; if (!e) return [ZERO, 0n, false];
    return [e.author === 'you' ? B.DEMO_ADDR : e.author, big(e.createdAt || 0), true];
  }
  function requirePublisher(t) { const [a,, f] = publisherOf(t); if (!f || lc(a) !== lc(B.DEMO_ADDR)) throw new Error('NotPublisher(' + t + ')'); }
  /// WorldRegistry._checkRung: the registrant's own Workshop track, or a public FamilyTracks draw.
  function requireRung(t) { const [a,, f] = publisherOf(t); if (f ? lc(a) !== lc(B.DEMO_ADDR) : !ftIsDraw(t)) throw new Error('NotPublisher(' + t + ')'); }
  /// WorldRegistry._setDailies + _checkDailyRace (dailies v2 + the 2026-09-29
  /// challenge daily and creator options: time target, leaderboard add-on).
  function setDailies(id, d) {
    if (!d[0]) return;
    if (num(d[1]) > 1 || num(d[3]) > 10000 || num(d[6]) === 0 || num(d[6]) > 10000 || num(d[4]) === 0 || num(d[4]) > num(d[6])) throw new Error('BadDailies');
    const W = rw(id), spec = specOf(d[7] || []), gk = num(d[8] || 0), mult = num(d[9] || 0), m = modeObj(W.mode);
    const tgt = num(d[10] || 0), lbShare = num(d[11] || 0), lbN = num(d[12] || 0), ev = num(m.winCondition) === 2;
    if (gk > 2) throw new Error('BadDailies');
    if (gk === 0 ? mult !== 0 : (mult <= 10000 || mult > 30000)) throw new Error('BadDailies');
    if (gk === 1 && !W.open) throw new Error('BadDailies');   // DG_WORLD: the open world's own IG ghost (entries carry no terms)
    if (W.open && !spec.w) throw new Error('BadDailies');   // challenge daily: maze required (its bud fee is charged on entry buds after the win)
    if (!ENGINE.worldMaze.validate(spec, m.winCondition, m.winEventClass, !!m.carryEnabled, hexBytes(m.tileClasses || '0x'), true)) throw new Error('BadDailies');
    if (tgt !== 0 && (tgt < 10000 || tgt > 50000 || ev)) throw new Error('BadDailies');
    if ((lbShare === 0) !== (lbN === 0) || lbShare > 5000 || lbN > 10 || (ev && lbN !== 0)) throw new Error('BadDailies');
    reg().dailies[id] = { enabled: true, feeAsset: num(d[1]), budFee: big(d[2]).toString(), ownerFeeBps: num(d[3]), claimBps: num(d[4]), claimCap: big(d[5]).toString(), budgetBps: num(d[6]),
      maze: ENGINE.worldMaze.specTuple(spec), ghostKind: gk, ghostMultBps: mult, targetMultBps: tgt, lbShareBps: lbShare, lbTopN: lbN };
  }
  function modeArr(m) { const a = Array.from(m); a[11] = a[11] instanceof Uint8Array ? '0x' + Array.from(a[11], x => x.toString(16).padStart(2, '0')).join('') : (a[11] || '0x'); return a.map(v => (typeof v === 'bigint' ? Number(v) : v)); }
  function registerW(rungs, trial, bar, dnf, ticks, name, mode, dailies, open, parent) {
    if (!num(bar) || !num(dnf)) throw new Error('BadTrialSpec');
    rungs = (rungs || []).map(num);
    if (!open && (rungs.length < 1 || rungs.length > 12)) throw new Error('BadRungCount');
    if (rungs.includes(num(trial))) throw new Error('TrialInRungs');
    if (!parent) requirePublisher(trial);
    rungs.forEach(requireRung);
    const id = reg().worlds.length + 1;
    reg().worlds.push({ creator: B.DEMO_ADDR, rungs, trial: num(trial), bar: num(bar), dnf: num(dnf), maxTicks: num(ticks), name: String(name),
      registeredAt: B.nowSec(), trialPublishedAt: num(publisherOf(trial)[1]), hasMode: !!mode, mode: mode ? modeArr(mode) : [0, 0, 0, false, 0, 0, 0, false, 0, 0, false, '0x', false, 0, false, 0],
      open: !!open, parent: parent || 0 });
    // an open world's dailies = the CHALLENGE daily (2026-09-29)
    if (dailies) { try { setDailies(id, dailies); } catch (e) { reg().worlds.pop(); throw e; } }
    return id;
  }
  function registerEntry(openId, rungs, name) {
    const p = rw(openId); if (!p) throw new Error('NoWorld'); if (!p.open) throw new Error('NotOpenWorld');
    const id = registerW(rungs, p.trial, p.bar, p.dnf, p.maxTicks, name, null, null, false, num(openId));
    const w = rw(id); w.hasMode = p.hasMode; w.mode = p.mode.slice(); w.trialPublishedAt = p.trialPublishedAt;
    return id;
  }
  // an ENTRY resolves to its OPEN world (owner ruling 2026-10-03: entries are
  // track cohorts for beating the IG, with no dailies of their own)
  const dailiesWorld = (id) => { const w = rw(id); if (!w) throw new Error('NoWorld'); return w.parent ? num(w.parent) : num(id); };
  const dailiesOf = (id) => reg().dailies[dailiesWorld(id)] || null;
  const dailiesTuple = (d) => d ? [true, d.feeAsset, big(d.budFee), d.ownerFeeBps, d.claimBps, big(d.claimCap), d.budgetBps, (d.maze || ENGINE.worldMaze.specTuple(null)), d.ghostKind || 0, d.ghostMultBps || 0,
    d.targetMultBps || 0, d.lbShareBps || 0, d.lbTopN || 0]
    : [false, 0, 0n, 0, 0, 0n, 0, ENGINE.worldMaze.specTuple(null), 0, 0, 0, 0, 0];
  // ---- CommunityCampaign ----
  const ccCarId = (player, w, slot) => kec([['str', 'CC.bud'], ['addr', player], ['u32', w], ['u8', slot]]);
  function cc() { return E.cc || (E.cc = { buds: {}, gen: {}, trainRaces: {} }); }
  function cbud(w, slot) { const st = cc(); st.buds[w] = st.buds[w] || {}; return st.buds[w][slot] || null; }
  function cl() { return E.cl || (E.cl = { pool: {}, owed: {}, earned: {}, dayOpened: {}, dayBudget: {}, claimed: {} }); }
  /// CommunityLoops.onBud: the dailies bud fee (owner share + pot).
  function loopsOnBud(w) {
    const dw = dailiesWorld(w), d = reg().dailies[dw];
    if (!d || !d.enabled || big(d.budFee) === 0n) return;
    const got = pullErc(d.feeAsset, B.ADDR.communityLoops, d.budFee);
    const cut = got * big(d.ownerFeeBps) / 10000n;
    const L = cl();
    L.owed[dw] = (big(L.owed[dw] || 0) + cut).toString(); L.earned[dw] = (big(L.earned[dw] || 0) + cut).toString();
    L.pool[dw] = (big(L.pool[dw] || 0) + got - cut).toString();
  }
  function ccBud(w, slot, parentCarId, seed, fromPet) {
    w = num(w); slot = num(slot);
    const W = rw(w); if (!W) throw new Error('NoWorld'); if (W.open) throw new Error('OpenWorld');
    if (slot >= 9) throw new Error('BadSlot');
    const prev = cbud(w, slot); if (prev && prev.pending) throw new Error('BudPending');
    let handled = false;
    if (W.parent && typeof IG_HOOK.onBud === 'function') handled = IG_HOOK.onBud(w);
    if (!handled) loopsOnBud(w);
    const st = cc(); st.gen[w] = st.gen[w] || {}; st.gen[w][slot] = (st.gen[w][slot] || 0) + 1;
    const childId = ccCarId(B.DEMO_ADDR, w, slot);
    budLike(parentCarId, childId, seed);
    st.buds[w][slot] = { exists: true, certified: false, pending: false, fromPet: !!fromPet, races: 0, trials: 0, walk: seed >>> 0, targetBlock: 0, parent: big(parentCarId).toString(),
      graduated: 0, probes: 0, sinceProbe: 0, lastRung: 0 };
    const log = { address: B.ADDR.communityCampaign, topics: [T3.ccBudded, padAddr(B.DEMO_ADDR), pad32(w)], args: [slot, childId, big(parentCarId), !!(prev && prev.exists), !!fromPet] };
    emit(log.address, log.topics, { args: log.args });
    return { status: '0x1', logs: [log] };
  }
  function ccTrain(w, slot, rungIdx, n) {
    w = num(w); slot = num(slot); n = num(n);
    if (n === 0 || n > TRAIN_CAP) throw new Error('TooManyRaces');
    const b = cbud(w, slot); if (!b || !b.exists) throw new Error('NoBud');
    if (b.certified) throw new Error('BudIsCertified'); if (b.pending) throw new Error('BudPending');
    const W = rw(w); rungIdx = num(rungIdx); if (rungIdx >= W.rungs.length) throw new Error('BadWorld');
    const G = ccGate(w), grad = b.graduated || 0;
    if (G) {   // THE GATE (CommunityCampaign.train): graduated rungs lock; rungs graduate in order
      if ((grad >> rungIdx) & 1) throw new Error('RungGraduated');
      const pre = (1 << rungIdx) - 1; if ((grad & pre) !== pre) throw new Error('RungLocked');
      const since = b.sinceProbe || 0;   // THE STOP RULE
      if ((since !== 0 && (b.lastRung || 0) !== rungIdx) || since + n > PROBE_DUE) throw new Error('ProbeDue');
      b.sinceProbe = since + n; b.lastRung = rungIdx;
    }
    const id = ccCarId(B.DEMO_ADDR, w, slot), kind = B.CHAIN.getNNBrain(id).kind, m = modeObj(W.mode), grads = popcount(grad);
    for (let s = 0; s < n; s++) {
      const life = b.races + s, drop = Math.floor(life * 8 / 10);
      const cfg = K().applyMode({ training: true, epsPct: drop >= 75 ? 15 : 90 - drop, decay: true, raceEps: [], alphaPpm: kind === 0 ? TAB_ALPHA : NN_ALPHA,
        nnExtInputs: kind !== 0, seed: (b.walk + life * 137) >>> 0 }, m);
      let trk = W.rungs[rungIdx];
      if (G && grads) {   // REHEARSAL 1 in rehearseEvery + the dropped NN alpha
        if (G.rehearse && life % G.rehearse === G.rehearse - 1) trk = W.rungs[kthBit(grad, Math.floor(life / G.rehearse) % grads)];
        if (kind !== 0 && G.alphaAfter) cfg.alphaPpm = G.alphaAfter;
      }
      race([id], trk, cfg);
    }
    b.races += n; cc().trainRaces[w] = (cc().trainRaces[w] || 0) + n;
    persistBrain(id);
    return { status: '0x1' };
  }
  const scoreOf = (res, W, m) => (m.winCondition === 2 ? eventTally(res, m.winEventClass) : (res.subjectFinished ? res.subjectSteps : W.dnf));
  const passesBar = (m, mean, bar) => (m.winCondition === 2 ? mean >= bar : mean <= bar);
  function ccTrial(w, slot) {
    w = num(w); slot = num(slot);
    const b = cbud(w, slot); if (!b || !b.exists) throw new Error('NoBud'); if (b.certified) throw new Error('BudIsCertified');
    const W = rw(w); if (W.parent) throw new Error('GhostWorld');
    if (!ccTrialOpen(w, b)) throw new Error('TrialLocked');
    const m = modeObj(W.mode), id = ccCarId(B.DEMO_ADDR, w, slot), kind = B.CHAIN.getNNBrain(id).kind;
    const seedBase = Number(kec([['str', 'CC.trial'], ['addr', B.DEMO_ADDR], ['u32', w], ['u8', slot], ['u32', b.trials]]) & 0xFFFFFFFFn);
    let total = 0;
    for (let r = 0; r < TRIAL_RACES; r++) {
      const cfg = K().applyMode({ raceEps: [TRIAL_EPS], maxTicks: W.maxTicks, nnExtInputs: kind !== 0, seed: (seedBase + r * 977) >>> 0 }, m);
      total += scoreOf(race([id], W.trial, cfg), W, m);
    }
    const mean = Math.floor(total * 10 / TRIAL_RACES);
    b.trials++;
    const cert = passesBar(m, mean, W.bar); if (cert) b.certified = true;
    const log = { address: B.ADDR.communityCampaign, topics: [T3.ccTrial, padAddr(B.DEMO_ADDR), pad32(w)], args: [slot, mean, cert] };
    emit(log.address, log.topics, { args: log.args });
    return { status: '0x1', logs: [log] };
  }
  // ---- FamilyTracks (src/FamilyTracks.sol): the built-in track families as
  // public draws + canonical probe pools (owner ruling 2026-10-03 B). Draws
  // get demo TrackManager ids from FT_TRACK_BASE.
  const FT_TRACK_BASE = 700000, FT_POOL = 8, FT_POOL_SEED0 = 100, FT_POOL_SCAN = 64;
  const FTS = { draw: 'c1f80ec9', buildPool: '7d168128', poolOf: '33f68b73', drawIdOf: '0e8622df', isDraw: '39a06023', drawOf: '82f4eab1', tilesOf: '767f2aa4' };
  function ft() { return E.ft || (E.ft = { tracks: {}, ids: {}, specs: {}, pools: {} }); }
  function ftValid(f, k) {
    if (f === 1) return k >= 0 && k <= 4;                                   // FLOW: TURNS J1 J3 GOO TRIAL
    if (f === 2) return k >= 11 && k <= 13;                                 // SPEED: SBOOST SSLICK STRIAL
    if (f === 3) return (k >= 5 && k <= 7) || (k >= 14 && k <= 17);         // HURDLE
    if (f === 4) return (k >= 8 && k <= 10) || (k >= 18 && k <= 21);        // CRATE
    if (f === 5) return k === 0 || (k >= 22 && k <= 24);                    // DELIVERY: daily, DSLOW DLANE DTRIAL
    if (f === 6) return k === 0 || k === 25 || k === 26;                    // FARM: daily, FFIELD FTRIAL
    return false;
  }
  function ftTiles(f, k, seed) {
    if (!ftValid(f, k)) throw new Error(`BadFamily(${f}, ${k})`);
    const g = (f <= 4 || k !== 0) ? ENGINE.worldMaze.flowTiles(k, seed) : ENGINE.worldMaze.familyGen(f, seed >>> 0);
    return { w: g.w, h: g.h, tiles: Array.from(g.tiles) };
  }
  function ftDraw(f, k, seed) {
    const F = ft(), key = `${f}:${k}:${seed >>> 0}`;
    if (F.ids[key] !== undefined) return F.ids[key];
    const t = ftTiles(f, k, seed >>> 0), id = FT_TRACK_BASE + Object.keys(F.tracks).length;
    F.tracks[id] = { w: t.w, h: t.h, tiles: t.tiles.map(x => x.toString(16).padStart(2, '0')).join('') };
    F.ids[key] = id; F.specs[id] = [f, k, seed >>> 0];
    return id;
  }
  const ftIsDraw = (id) => !!ft().specs[num(id)];
  const ftHash = (t) => `${t.w}:${t.h}:${t.tiles.join(',')}`;
  function ftBuildPool(f, k) {
    const F = ft(), key = `${f}:${k}`;
    if (F.pools[key]) return F.pools[key];
    const ids = [], seen = new Set();
    for (let s = FT_POOL_SEED0; s < FT_POOL_SEED0 + FT_POOL_SCAN && ids.length < FT_POOL; s++) {
      const h = ftHash(ftTiles(f, k, s));
      if (seen.has(h)) continue;
      seen.add(h); ids.push(ftDraw(f, k, s));
    }
    if (!ids.length) throw new Error('ShortPool');
    F.pools[key] = ids;
    return ids;
  }
  function ftCall(sel, args) {
    const F = ft();
    switch (sel) {
      case FTS.poolOf: return [(F.pools[`${num(args[0])}:${num(args[1])}`] || []).map(big)];
      case FTS.drawIdOf: { const id = F.ids[`${num(args[0])}:${num(args[1])}:${num(args[2]) >>> 0}`]; return [id !== undefined, big(id || 0)]; }
      case FTS.isDraw: return [ftIsDraw(args[0])];
      case FTS.drawOf: { const sp = F.specs[num(args[0])]; return sp ? [true, sp[0], sp[1], sp[2]] : [false, 0, 0, 0]; }
      case FTS.tilesOf: { const t = ftTiles(num(args[0]), num(args[1]), num(args[2]) >>> 0); return [t.w, t.h, Uint8Array.from(t.tiles)]; }
    }
    return undefined;
  }
  // ---- the probe-gated curriculum on community / entry worlds
  // (CommunityCampaign.armCurriculum / probe / rungState; WorldCampaign's gate)
  const SELF_PROBE_EPS = 4;   // CommunityCampaign.SELF_PROBE_EPS
  const ccCur = (w) => (cc().cur || {})[num(w)] || null;
  const ccGate = (w) => { const c = ccCur(w); return c ? { probeRaces: c.g[0], reviewRaces: c.g[1], probeEps: c.g[2], rehearse: c.g[3], probeMult: c.g[4], alphaAfter: c.g[5] } : null; };
  const ccTrialOpen = (w, b) => { const c = ccCur(w); return !c || (b.graduated || 0) === c.all; };
  const tileKey = (id) => { const t = trackInfo(id); return `${t.w}:${t.h}:${Array.from(t.tiles).join(',')}`; };
  function ccArm(w, fams, g) {
    const W = rw(w); if (!W) throw new Error('NoWorld'); if (W.open) throw new Error('OpenWorld');
    if (lc(W.creator) !== lc(B.DEMO_ADDR)) throw new Error('NotCreator');
    if (ccCur(w)) throw new Error('AlreadySet');
    if (cc().trainRaces[w]) throw new Error('WorldInPlay');
    g = Array.from(g).map(num); fams = Array.from(fams).map(num);
    const ev = num(modeObj(W.mode).winCondition) === 2, n = W.rungs.length;
    if (fams.length !== n || g[0] === 0 || g[0] > 16 || g[1] > 16 || g[2] > 100 || g[4] < (ev ? 1 : 10000) || g[5] > NN_ALPHA) throw new Error('BadGate');
    const rungKeys = new Set(W.rungs.map(tileKey));
    const pools = [], optOf = (id) => { if (ev) return 0; const t = trackInfo(id); return ENGINE.optimalTicks(t.w, t.h, Array.from(t.tiles), Array.from(t.starts)); };
    let selfMask = 0;
    fams.forEach((f, i) => {
      if (f === 0) { selfMask |= 1 << i; pools.push([{ id: W.rungs[i], opt: optOf(W.rungs[i]) }]); return; }
      const ids = ft().pools[`${f >> 8}:${f & 255}`];
      if (!ids || !ids.length) throw new Error(`NoPool(${f})`);
      const keep = ids.filter(id => !rungKeys.has(tileKey(id)));   // the tile guard
      if (!keep.length) throw new Error(`NoPool(${f})`);
      pools.push(keep.map(id => ({ id, opt: optOf(id) })));
    });
    (cc().cur || (cc().cur = {}))[w] = { g, fams, selfMask, all: 2 ** n - 1, pools };
    return { status: '0x1' };
  }
  function ccProbe(w, slot, rungIdx) {
    const b = cbud(w, slot); if (!b || !b.exists) throw new Error('NoBud'); if (b.pending) throw new Error('BudPending');
    const C = ccCur(w), G = ccGate(w); if (!G) throw new Error('NotGated');
    if (rungIdx >= C.pools.length) throw new Error('BadWorld');
    const W = rw(w), m = modeObj(W.mode), ev = num(m.winCondition) === 2;
    const seedBase = Number(kec([['str', 'CC.probe'], ['addr', B.DEMO_ADDR], ['u32', w], ['u8', slot], ['u256', rungIdx], ['u32', b.probes || 0]]) & 0xFFFFFFFFn);
    b.probes = (b.probes || 0) + 1;
    if ((b.lastRung || 0) === rungIdx) b.sinceProbe = 0;   // the stop rule: the rung was probed
    const grad = b.graduated || 0, others = grad & ~(1 << rungIdx), cnt = popcount(others);
    const total = G.probeRaces + (cnt ? G.reviewRaces : 0);
    const id = ccCarId(B.DEMO_ADDR, w, slot), kind = B.CHAIN.getNNBrain(id).kind;
    const steps = [], bars = [];
    let passed = true;
    for (let k = 0; k < total && passed; k++) {
      let r = rungIdx, e, seed;
      if (k < G.probeRaces) { const pool = C.pools[r]; e = pool[(seedBase + k) % pool.length]; seed = (seedBase + k * 977) >>> 0; }
      else { const q = k - G.probeRaces; r = kthBit(others, (seedBase + q) % cnt); const pool = C.pools[r]; e = pool[(Math.floor(seedBase / 256) + q) % pool.length]; seed = (seedBase + 7919 * (q + 1)) >>> 0; }
      const eps = ((C.selfMask >> r) & 1) && G.probeEps < SELF_PROBE_EPS ? SELF_PROBE_EPS : G.probeEps;
      const bar = ev ? G.probeMult : barTicks(e.opt, G.probeMult);
      const res = race([id], e.id, K().applyMode({ raceEps: [eps], maxTicks: ev ? W.maxTicks : bar, nnExtInputs: kind !== 0, seed }, m));
      const sc = ev ? eventTally(res, m.winEventClass) : (res.subjectFinished ? res.subjectSteps : 0);
      steps.push(sc); bars.push(bar);
      passed = ev ? sc >= bar : (sc !== 0 && sc <= bar);
    }
    let graduated = false;
    if (passed && !b.certified && !((grad >> rungIdx) & 1)) {
      const pre = (1 << rungIdx) - 1;
      if ((grad & pre) === pre) { b.graduated = grad | (1 << rungIdx); graduated = true; }
    }
    const log = { address: B.ADDR.communityCampaign, topics: [TOPICS.probe, padAddr(B.DEMO_ADDR), pad32(w)], args: [slot, big(rungIdx), passed, graduated, steps, bars] };
    emit(log.address, log.topics, { args: log.args });
    return { status: '0x1', logs: [log] };
  }
  /// CommunityLoops.dailyGhostOf: DG_BRAIN -> the creator's snapshot;
  /// DG_WORLD -> the IG's posted BRAIN ghost (an entry: its open world's; an
  /// open world: its own — the challenge daily).
  function clDailyGhostOf(w) {
    const dw = dailiesWorld(w), d = reg().dailies[dw]; if (!d) return 0n;
    if (d.ghostKind === 2) return big(cl().ghostCar ? cl().ghostCar[dw] || 0 : 0);
    if (d.ghostKind === 1) { const c = igS().ch[dw]; return c && c.kind === 2 ? big(c.ghostCarId) : 0n; }
    return 0n;
  }
  function clTierPay(pot, d, mult, already, left) {
    let want = pot * big(d.claimBps) / 10000n * big(mult) / 10000n;
    if (big(d.claimCap) !== 0n) { const cap = big(d.claimCap) * big(mult) / 10000n; if (want > cap) want = cap; }
    let pay = want > already ? want - already : 0n;
    if (pay > left) pay = left;
    return pay;
  }
  function clDaily(w, slot) {
    w = num(w);
    if (rw(w).open) throw new Error('OpenWorld');   // no buds live in an open world: claim with an entry's bud
    return clClaim(dailiesWorld(w), w, slot);       // an entry's daily IS the challenge daily
  }
  /// CommunityLoops.claimChallengeDaily: a bud from ANY entry of the open world.
  function clChallenge(openId, entryId, slot) {
    const O = rw(openId), E2 = rw(entryId);
    if (!O || !E2 || !O.open || num(E2.parent) !== num(openId)) throw new Error('NotEntryOf');
    return clClaim(num(openId), num(entryId), slot);
  }
  /// The day's time target: ceil(optimalTicks(track) x mult), once per (day, dw).
  function clTarget(dw, mult, track, day) {
    const L = cl(); L.target = L.target || {};
    const k = `${day}:${dw}`;
    if (L.target[k] === undefined) {
      const t = trackInfo(track);
      const opt = ENGINE.optimalTicks(t.w, t.h, t.tiles, t.starts);
      L.target[k] = Math.min(0xFFFE, Math.ceil(opt * mult / 10000));
    }
    return L.target[k];
  }
  function lbBoard(ck) { const L = cl(); L.lb = L.lb || {}; return L.lb[ck] || (L.lb[ck] = { reserve: '0', claimed: '0', swept: false, keys: [], cnt: {}, mine: 0, claimedMe: false }); }
  /// _openDay: the budget fixed at the first achiever, the leaderboard share carved out.
  function clOpenDay(d, dw, ck) {
    const L = cl();
    if (L.dayOpened[ck]) return;
    L.dayOpened[ck] = true;
    const pot = big(L.pool[dw] || 0), budget = pot * big(d.budgetBps) / 10000n, lb = budget * big(d.lbShareBps || 0) / 10000n;
    if (lb !== 0n) { lbBoard(ck).reserve = lb.toString(); L.pool[dw] = (pot - lb).toString(); }
    L.dayBudget[ck] = (budget - lb).toString();
  }
  /// _lbEnter (the demo has one wallet: its best time on a pruned sorted board).
  function lbEnter(ck, n, steps) {
    const b = lbBoard(ck);
    if (b.mine && b.mine <= steps) return;
    if (b.mine) { b.cnt[b.mine]--; if (!b.cnt[b.mine]) { delete b.cnt[b.mine]; b.keys = b.keys.filter(k => k !== b.mine); } }
    b.mine = steps;
    b.cnt[steps] = (b.cnt[steps] || 0) + 1;
    if (!b.keys.includes(steps)) b.keys.push(steps);
    b.keys.sort((x, y) => x - y);
    let ahead = 0;
    b.keys = b.keys.filter(k => { const keep = ahead < n; ahead += b.cnt[k]; if (!keep) delete b.cnt[k]; return keep; });
  }
  function lbShare(dw, day) {
    const d = reg().dailies[dw]; if (!d || !d.lbTopN) return 0n;
    const b = lbBoard(`${day}:${dw}`); if (!b.mine || !b.cnt[b.mine]) return 0n;
    let ahead = 0; for (const k of b.keys) if (k < b.mine) ahead += b.cnt[k];
    const n = d.lbTopN, group = b.cnt[b.mine];
    if (ahead >= n) return 0n;
    const places = ahead + group > n ? n - ahead : group;
    return big(b.reserve) * big(places) / big(n) / big(group);
  }
  function clClaim(dw, budWorld, slot) {
    slot = num(slot);
    const d = reg().dailies[dw];
    if (!d || !d.enabled) throw new Error('NoDailies');
    if (slot >= 9) throw new Error('BadSlot');
    const b = cbud(budWorld, slot); if (!b || !b.exists) throw new Error('NoBud');
    const W = rw(dw), day = today(), m = modeObj(W.mode);
    const spec = specOf(d.maze);
    let track, maxTicks;
    if (spec.w) { const r = rollMaze(2, dw, spec); if (r.ok) { track = r.trackId; maxTicks = spec.maxTicks; } }
    if (track === undefined) { if (!W.rungs.length) throw new Error('NoDailyMaze'); track = W.rungs[day % W.rungs.length]; maxTicks = 0; }
    const id = ccCarId(B.DEMO_ADDR, budWorld, slot), ghost = clDailyGhostOf(dw);
    const seed = Number(kec([['str', 'CL.daily'], ['u32', dw], ['u32', day], ['u256', track]]) & 0xFFFFFFFFn);
    const { res, achieved: ok, beat } = dailyRace(ghost ? [id, ghost] : [id], track, maxTicks, seed, m);
    const steps = ok ? res.subjectSteps : 0;
    let achieved = ok, tgt = 0;
    if (d.targetMultBps) { tgt = clTarget(dw, d.targetMultBps, track, day); achieved = ok && steps <= tgt; }
    const L = cl(), ck = `${day}:${dw}`;
    L.ghostClaimed = L.ghostClaimed || {}; L.paid = L.paid || {};
    const payout = (mult, already) => {
      clOpenDay(d, dw, ck);
      const pot = big(L.pool[dw] || 0);
      const left = big(L.dayBudget[ck]);
      const pay = clTierPay(pot, d, mult, already, left);
      if (pay !== 0n) { L.dayBudget[ck] = (left - pay).toString(); L.pool[dw] = (pot - pay).toString(); }
      return pay;
    };
    let paid = 0n;
    if (beat && !L.ghostClaimed[ck]) { L.ghostClaimed[ck] = true; L.claimed[ck] = true; paid = payout(d.ghostMultBps, big(L.paid[ck] || 0)); }
    else if (achieved && !L.claimed[ck]) { L.claimed[ck] = true; paid = payout(10000, 0n); }
    if (paid !== 0n) { L.paid[ck] = (big(L.paid[ck] || 0) + paid).toString(); addBal(d.feeAsset, paid); }
    if (achieved && d.lbTopN) { clOpenDay(d, dw, ck); lbEnter(ck, d.lbTopN, steps); }
    const logs = [];
    if (d.targetMultBps) {
      const t0 = { address: B.ADDR.communityLoops, topics: [T3.clDailyTimed, padAddr(B.DEMO_ADDR), pad32(dw)], args: [day, steps, tgt] };
      emit(t0.address, t0.topics, { args: t0.args }); logs.push(t0);
    }
    const log = { address: B.ADDR.communityLoops, topics: [T3.clDailyRun, padAddr(B.DEMO_ADDR), pad32(dw)], args: [slot, day, big(track), achieved, paid] };
    emit(log.address, log.topics, { args: log.args });
    logs.push(log);
    if (ghost) {
      const g2 = { address: B.ADDR.communityLoops, topics: [DTOPIC2.ghostRun, padAddr(B.DEMO_ADDR), pad32(dw)], args: [day, ghost, beat, paid] };
      emit(g2.address, g2.topics, { args: g2.args }); logs.push(g2);
    }
    return { status: '0x1', logs };
  }
  function clLbClaim(w, day) {
    const dw = dailiesWorld(w); day = num(day);
    if (day >= today()) throw new Error('DayNotClosed');
    const b = lbBoard(`${day}:${dw}`);
    if (b.swept) throw new Error('Swept');
    const amt = lbShare(dw, day);
    if (amt === 0n || b.claimedMe) throw new Error('NothingToClaim');
    b.claimedMe = true; b.claimed = (big(b.claimed) + amt).toString();
    addBal(reg().dailies[dw].feeAsset, amt);
    return { status: '0x1' };
  }
  function clLbSweep(w, day) {
    const dw = dailiesWorld(w); day = num(day);
    if (today() <= day + LB_CLAIM_DAYS) throw new Error('DayNotClosed');
    const b = lbBoard(`${day}:${dw}`);
    if (b.swept) throw new Error('Swept');
    b.swept = true;
    const back = big(b.reserve) - big(b.claimed);
    cl().pool[dw] = (big(cl().pool[dw] || 0) + back).toString();
    return { status: '0x1' };
  }
  /// CommunityLoops.snapshotDailyGhost: creator-only, set-once, DG_BRAIN only.
  function clSnapshot(w, srcW, srcSlot) {
    const dw = dailiesWorld(w), d = reg().dailies[dw];
    if (lc(rw(dw).creator) !== lc(B.DEMO_ADDR)) throw new Error('NotWorldOwner');
    if (!d || d.ghostKind !== 2) throw new Error('NotBrainGhost');
    const L = cl(); L.ghostCar = L.ghostCar || {};
    if (L.ghostCar[dw]) throw new Error('AlreadySet');
    if (num(srcSlot) >= 9) throw new Error('BadSlot');
    const b = cbud(num(srcW), num(srcSlot)); if (!b || !b.exists) throw new Error('NoBud');
    const src = ccCarId(B.DEMO_ADDR, num(srcW), num(srcSlot)), g = kec([['str', 'CL.dghost'], ['u32', dw]]);
    const s32 = Number(g & 0xFFFFFFFFn);
    B.CHAIN.setBrainKind(g, B.CHAIN.getNNBrain(src).kind, s32);
    B.CHAIN.breedBrains(src, src, g, s32, 0, 100);
    persistBrain(g);
    L.ghostCar[dw] = g.toString();
    return { status: '0x1' };
  }
  const IG_HOOK = {};   // phase 4 fills onBud / onCertified / ghostOf

  CALL_HANDLERS.push((to, sel, types, args) => {
    const A = B.ADDR;
    if (to === A.cdt || to === A.token) {
      if (sel === SEL.balanceOf) return [lc(args[0]) === lc(B.DEMO_ADDR) ? balOf(to === A.token ? 1 : 0) : 0n];
      if (sel === SEL.allowance) return [big(erc()[to === A.token ? 'bytes' : 'cdt'][args[1]] || 0)];
    }
    if (to === A.workshop && sel === CSEL3.wsPublisherOf) return publisherOf(args[0]);
    if (to === A.worldRegistry && sel !== CSEL3.wrFamilyTracks) {
      const W = (sel !== CSEL3.wrCount) ? rw(args[0]) : null;
      if (sel !== CSEL3.wrCount && !W) throw new Error('NoWorld');
      switch (sel) {
        case CSEL3.wrCount: return [reg().worlds.length];
        case CSEL3.wrSpec: return [W.creator, W.rungs.map(big), big(W.trial), W.bar, W.dnf, W.maxTicks, big(W.registeredAt), W.name];
        case CSEL3.wrKind: return [W.open, W.parent];
        case CSEL3.wrMode: { const m = W.mode.slice(); m[11] = hexBytes(m[11]); return [W.hasMode, m]; }
        case CSEL3.wrRules: return [1];
        case CSEL3.wrDailies: return [dailiesTuple(dailiesOf(args[0]))];
        case CSEL3.wrDailiesWorld: return [dailiesWorld(args[0])];
        case CSEL3.wrTrialOf: return [big(W.trial)];
        case CSEL3.wrAdvantage: return [Math.floor(W.trialPublishedAt / 86400) < Math.floor(W.registeredAt / 86400), big(W.trialPublishedAt), big(W.registeredAt)];
      }
    }
    if (to === A.worldRegistry && sel === CSEL3.wrFamilyTracks) return [A.familyTracks];
    if (to === A.familyTracks) return ftCall(sel, args);
    if (to === A.communityCampaign) {
      switch (sel) {
        case CSEL3.ccBudInfo: { const b = lc(args[0]) === lc(B.DEMO_ADDR) ? cbud(num(args[1]), num(args[2])) : null; return [!!(b && b.exists), !!(b && b.certified), b ? b.races : 0, b ? b.trials : 0, ccCarId(args[0], num(args[1]), num(args[2]))]; }
        case CSEL3.ccBudDetail: { const b = cbud(num(args[1]), num(args[2])); return [!!(b && b.pending), !!(b && b.fromPet), big(b ? b.targetBlock : 0), big(b ? b.parent : 0), ((cc().gen[num(args[1])] || {})[num(args[2])]) || 0]; }
        case CSEL3.ccWorldTrainingRaces: return [cc().trainRaces[num(args[0])] || 0];
        case CSEL3.ccBudCarId: return [ccCarId(args[0], num(args[1]), num(args[2]))];
        case CSEL3.ccCurriculumOf: { const c = ccCur(num(args[0])); return c ? [[c.g[0], c.g[1], c.g[2], c.g[3], c.g[4], c.g[5]], c.fams.slice(), big(c.selfMask)] : [[0, 0, 0, 0, 0, 0], [], 0n]; }
        case CSEL3.ccProbePoolOf: { const c = ccCur(num(args[0])); return [c && c.pools[num(args[1])] ? c.pools[num(args[1])].map(e => (big(e.id) << 16n) | big(e.opt)) : []]; }
        case CSEL3.ccRungState: { const w = num(args[1]), b = lc(args[0]) === lc(B.DEMO_ADDR) ? cbud(w, num(args[2])) : null, c = ccCur(w), grad = (b && b.graduated) || 0;
          return [big(grad), big(c ? ((grad + 1) & ~grad & c.all) : 0), (b && b.probes) || 0, (b && b.sinceProbe) || 0, (b && b.lastRung) || 0, b ? ccTrialOpen(w, b) : !c]; }
      }
    }
    if (to === A.communityLoops) {
      const L = cl();
      switch (sel) {
        case CSEL3.clToday: return [today()];
        case CSEL3.clInfo: { const dw = dailiesWorld(args[0]); return [dw, dailiesTuple(reg().dailies[dw]), big(L.pool[dw] || 0), big(L.owed[dw] || 0), big(L.earned[dw] || 0)]; }
        case CSEL3.clDayOpened: return [!!L.dayOpened[`${num(args[0])}:${num(args[1])}`]];
        case CSEL3.clDayBudget: return [big(L.dayBudget[`${num(args[0])}:${num(args[1])}`] || 0)];
        case CSEL3.clDailyClaimed: return [!!L.claimed[`${num(args[0])}:${num(args[1])}`]];
        case DSEL2.ghostClaimed: return [!!(L.ghostClaimed || {})[`${num(args[0])}:${num(args[1])}`]];
        case DSEL2.dailyPaid: return [big((L.paid || {})[`${num(args[0])}:${num(args[1])}`] || 0)];
        case DSEL2.dailyGhostOf: return [clDailyGhostOf(args[0])];
        case DSEL2.ghostCar: return [big((L.ghostCar || {})[num(args[0])] || 0)];
        case DSEL2.dailyMaze: return [A.worldDailyMaze];
        case CSEL3.clLbOf: { const dw = dailiesWorld(args[0]), b = lbBoard(`${num(args[1])}:${dw}`); return [big(b.reserve), big(b.claimed), b.swept, b.keys.slice(), b.keys.map(k => b.cnt[k])]; }
        case CSEL3.clLbShare: return [lc(args[2]) === lc(B.DEMO_ADDR) ? lbShare(dailiesWorld(args[0]), num(args[1])) : 0n];
        case CSEL3.clLbKey: { const b = lbBoard(`${num(args[0])}:${num(args[1])}`); return [lc(args[2]) === lc(B.DEMO_ADDR) ? b.mine : 0]; }
        case CSEL3.clLbClaimed: { const b = lbBoard(`${num(args[0])}:${num(args[1])}`); return [lc(args[2]) === lc(B.DEMO_ADDR) && b.claimedMe]; }
        case CSEL3.clTarget: { const t = (L.target || {})[`${num(args[1])}:${dailiesWorld(args[0])}`]; return [t === undefined ? 0 : t]; }
      }
    }
    return undefined;
  });
  SEND_HANDLERS.push((to, sel, types, args) => {
    const A = B.ADDR;
    if ((to === A.cdt || to === A.token) && sel === SEL.approve) { erc()[to === A.token ? 'bytes' : 'cdt'][args[0]] = big(args[1]).toString(); return { status: '0x1' }; }
    if (to === A.cdt && sel === SEL.mint) { if (lc(args[0]) === lc(B.DEMO_ADDR)) addBal(0, big(args[1])); return { status: '0x1' }; }
    if (to === A.worldRegistry) {
      switch (sel) {
        case CSEL3.wrRegisterFull: registerW(args[0], args[1], args[2], args[3], args[4], args[5], args[6], args[7], false, 0); return { status: '0x1' };
        case CSEL3.wrRegisterOpenFull: registerW([], args[0], args[1], args[2], args[3], args[4], args[5], args[6], true, 0); return { status: '0x1' };
        case CSEL3.wrRegisterEntry: registerEntry(args[0], args[1], args[2]); return { status: '0x1' };
      }
    }
    if (to === A.familyTracks) {
      if (sel === FTS.draw) { ftDraw(num(args[0]), num(args[1]), num(args[2])); return { status: '0x1' }; }
      if (sel === FTS.buildPool) { ftBuildPool(num(args[0]), num(args[1])); return { status: '0x1' }; }
    }
    if (to === A.communityCampaign) {
      switch (sel) {
        case CSEL3.ccBudFromPet: if (!B.isMyToken(args[2])) throw new Error('NotYourPet'); ensurePetBrain(args[2]); return ccBud(args[0], args[1], big(args[2]), num(args[3]), true);
        case CSEL3.ccBudFromBud: { const src = cbud(num(args[2]), num(args[3])); if (!src || !src.exists) throw new Error('NoBud'); if (!src.certified) throw new Error('SourceNotCertified'); return ccBud(args[0], args[1], ccCarId(B.DEMO_ADDR, num(args[2]), num(args[3])), num(args[4]), false); }
        case CSEL3.ccBudFromCampaignBud: { const src = bud(num(args[2]), num(args[3])); if (!src || !src.exists) throw new Error('NoBud'); if (!src.certified) throw new Error('SourceNotCertified'); return ccBud(args[0], args[1], budCarId(B.DEMO_ADDR, num(args[2]), num(args[3])), num(args[4]), false); }
        case CSEL3.ccDelete: { const b = cbud(num(args[0]), num(args[1])); if (!b || !b.exists) throw new Error('NoBud'); if (b.pending) throw new Error('BudPending'); delete cc().buds[num(args[0])][num(args[1])]; return { status: '0x1' }; }
        case CSEL3.ccTrain: return ccTrain(args[0], args[1], args[2], args[3]);
        case CSEL3.ccTrial: return ccTrial(args[0], args[1]);
        case CSEL3.ccArm: return ccArm(num(args[0]), args[1], args[2]);
        case CSEL3.ccProbe: return ccProbe(num(args[0]), num(args[1]), num(args[2]));
        case CSEL3.ccCommitGhost: if (IG_HOOK.commit) return IG_HOOK.commit(num(args[0]), num(args[1])); break;
        case CSEL3.ccSettleGhost: if (IG_HOOK.settle) return IG_HOOK.settle(num(args[1]), num(args[2])); break;
      }
    }
    if (to === A.communityLoops) {
      const L = cl();
      switch (sel) {
        case CSEL3.clFund: { const dw = dailiesWorld(args[0]), d = reg().dailies[dw]; if (!d) throw new Error('NoDailies'); const got = pullErc(d.feeAsset, A.communityLoops, args[1]); L.pool[dw] = (big(L.pool[dw] || 0) + got).toString(); return { status: '0x1' }; }
        case CSEL3.clClaimOwner: { const dw = dailiesWorld(args[0]); if (lc(rw(dw).creator) !== lc(B.DEMO_ADDR)) throw new Error('NotWorldOwner'); const amt = big(L.owed[dw] || 0); if (amt === 0n) throw new Error('NothingToClaim'); L.owed[dw] = '0'; addBal(reg().dailies[dw].feeAsset, amt); return { status: '0x1' }; }
        case CSEL3.clClaimDaily: return clDaily(args[0], args[1]);
        case CSEL3.clChallenge: return clChallenge(args[0], args[1], args[2]);
        case CSEL3.clLbClaim: return clLbClaim(args[0], args[1]);
        case CSEL3.clLbSweep: return clLbSweep(args[0], args[1]);
        case DSEL2.snapshot: return clSnapshot(args[0], args[1], args[2]);
        case DSEL2.rollDaily: { const dw = dailiesWorld(args[0]), d = reg().dailies[dw]; const sp = specOf(d ? d.maze : []); if (!sp.w) throw new Error('NoDailyMaze'); rollMaze(2, dw, sp); return { status: '0x1' }; }
      }
    }
    return undefined;
  });
  LOG_ADDRS.push('demo-cc', 'demo-cl', 'demo-wr');

  // ================================================== phase 4: Inverted Ghost
  const IGS = {
    post: '6fa3bdf8', ghostTrialOf: '91db6867', difficulty: 'a27c2e75', enroll: '5d259ff0', info: '35e72917', ghostOf: '95858d62', live: '3b17b4ea',
    certCount: '8d6dfb60', certAt: '2c8279dc', fewestRaces: '9870ea4f', fewestEntry: '332d0c6c',
    owed: 'ef8b593c', claim: '04951891', enrolled: 'e59d65eb', copied: 'c1db525d', ticks: 'f42bc081',
    provenance: '14c566b6', brainOn: '4edb00b7', ghostCarIdOf: '27fb20d0', validateScript: '819a2654',
  };
  const GHOST_WINS_NEEDED = 8;          // CommunityCampaign.GHOST_WINS_NEEDED (measured 2026-09-28): BRAIN ghosts only
  const MIN_MULTIPLE_BPS = 10000;       // CampaignLib.MIN_MULTIPLE_BPS (1.00x of the best time)
  const GHOST_NO_CONTACT_TILES = 255;   // CampaignLib.GHOST_NO_CONTACT_TILES: non-colliding ghost car
  function igS() { return E.ig || (E.ig = { ch: {}, certs: {}, enrolled: {}, copied: {}, claims: {}, owed: {} }); }
  const ghostCarIdOf = (w) => kec([['str', 'IG.ghost'], ['u32', w]]);
  function trackInfo(id) { return B.CHAIN.getTrack(trk(id)); }
  const contentHash = (id) => { const t = trackInfo(id); return K().toHex(K().keccak256(Uint8Array.from([t.w, t.h, ...t.tiles]))); };
  function barSane(m, bar, dnf, t) {
    if (m.winCondition === 2) return bar > 0;
    const par = t.fastest;
    if (dnf <= par) return false;
    if (bar >= dnf * 10) return false;
    let mx = 1; for (const b of t.tiles) { const sp = K().TileTable.speed(b); if (sp > mx) mx = sp; }
    return bar * mx >= par * 10;
  }
  function igPost(openId, spec, terms) {
    openId = num(openId);
    const asset = num(terms[0]); if (asset > 1) throw new Error('BadFeeAsset');
    const S2 = igS(); if (S2.ch[openId]) throw new Error('AlreadyPosted');
    if (num(terms[2]) > 10000) throw new Error('OwnerFeeTooHigh');
    const W = rw(openId); if (!W || !W.open) throw new Error('NotOpenWorld');
    if (lc(W.creator) !== lc(B.DEMO_ADDR)) throw new Error('NotCreator');
    const t = trackInfo(W.trial), m = modeObj(W.mode);
    const kind = num(spec[0]), multipleBps = num(spec[6] || 0);
    // _checkWorld: TIMED = TIME_BAR / SCRIPTED on a racing world (a multiple of the
    // best time); untimed (BRAIN, EVENT_COUNT) keeps the registered bar + sanity band
    const timed = kind !== 2 && m.winCondition !== 2;
    if (!timed) {
      if (multipleBps !== 0) throw new Error('InsaneMultiple(' + multipleBps + ',0)');
      if (!barSane(m, W.bar, W.dnf, t)) throw new Error('InsaneBar');
    }
    const best0 = timed && kind === 0 ? ENGINE.optimalTicks(t.w, t.h, t.tiles, t.starts) : 0;
    const c = { kind, poster: B.DEMO_ADDR, par: t.fastest, feeAsset: asset, feeAmount: big(terms[1]).toString(), ownerFeeBps: num(terms[2]),
      pot: '0', ownerEarned: '0', trialHash: contentHash(W.trial), winnerEntry: 0, winnerPlayer: ZERO, winnerRaces: 0, wonAt: 0, ghostTicks: 0,
      ghostCarId: '0', sourceKind: 0, sourceWorldId: 0, sourceSlot: 0, sourceCarId: '0', postedAt: B.nowSec() };
    const gid = ghostCarIdOf(openId);
    if (kind === 2) {
      const sk = num(spec[1]); let src;
      if (sk === 0) { if (!B.isMyToken(spec[2])) throw new Error('NotYourBrain'); ensurePetBrain(spec[2]); src = big(spec[2]); }
      else if (sk === 1) { const b = cbud(num(spec[3]), num(spec[4])); if (!b || !b.exists) throw new Error('NotYourBrain'); src = ccCarId(B.DEMO_ADDR, num(spec[3]), num(spec[4])); }
      else if (sk === 2) { const b = bud(num(spec[3]), num(spec[4])); if (!b || !b.exists) throw new Error('NotYourBrain'); src = budCarId(B.DEMO_ADDR, num(spec[3]), num(spec[4])); }
      else throw new Error('BadSource');
      const seed = Number(gid & 0xFFFFFFFFn);
      B.CHAIN.setBrainKind(gid, B.CHAIN.getNNBrain(src).kind, seed);
      B.CHAIN.breedBrains(src, src, gid, seed, 0, 100);
      persistBrain(gid);
      Object.assign(c, { ghostCarId: gid.toString(), sourceKind: sk, sourceWorldId: num(spec[3]), sourceSlot: num(spec[4]), sourceCarId: src.toString() });
    } else if (kind === 1) {
      const script = Uint8Array.from(spec[5] instanceof Uint8Array ? spec[5] : hexBytes(spec[5]));
      const v = B.CHAIN.validateScript(trk(W.trial), script, K().applyMode({ raceEps: [4], maxTicks: W.maxTicks }, m));
      if (!v.legal) throw new Error('IllegalScript(' + v.illegalAt + ')');
      if (!v.finishes) throw new Error('ScriptNoFinish');
      B.CHAIN.registerScriptedCar(gid, script);
      E.scripts = E.scripts || {}; E.scripts[gid.toString()] = Array.from(script);
      Object.assign(c, { ghostCarId: gid.toString(), ghostTicks: v.finishTicks });
    } else if (kind !== 0) throw new Error('GhostKindDisabled');
    if (timed) {   // _setMultiple
      const best = kind === 1 ? c.ghostTicks : best0, bar = ENGINE.worldMaze.barTicksOf(best, multipleBps);
      if (multipleBps < MIN_MULTIPLE_BPS || bar >= (W.maxTicks || 100)) throw new Error('InsaneMultiple(' + multipleBps + ',' + best + ')');
      Object.assign(c, { bestTicks: best, multipleBps, barTicks: bar });
    }
    S2.ch[openId] = c;
    return { status: '0x1' };
  }
  function igEnroll(entryId) {
    entryId = num(entryId);
    const W = rw(entryId); if (!W || !W.parent) throw new Error('NotEntryWorld');
    const S2 = igS(), c = S2.ch[W.parent]; if (!c) throw new Error('NoChallenge');
    if (S2.enrolled[entryId]) throw new Error('AlreadyEnrolled');
    const claims = S2.claims[W.parent] || (S2.claims[W.parent] = {});
    for (const r of W.rungs) {
      const h = contentHash(r);
      if (h === c.trialHash) throw new Error('TrialCopy(' + r + ')');
      const [, pubAt, found] = publisherOf(r);
      if (!found) continue;   // a FamilyTracks draw: public content, claims nothing
      const pub = num(pubAt);
      const cl2 = claims[h];
      if (!cl2) claims[h] = { creator: W.creator, publishedAt: pub, entry: entryId };
      else if (lc(cl2.creator) === lc(W.creator)) { /* same author: fine */ }
      else if (pub < cl2.publishedAt) { S2.copied[cl2.entry] = true; claims[h] = { creator: W.creator, publishedAt: pub, entry: entryId }; }
      else throw new Error('CopiedRung(' + r + ')');
    }
    S2.enrolled[entryId] = true;
    return { status: '0x1' };
  }
  const owedAdd = (openId, who, amt) => { const o = igS().owed[openId] || (igS().owed[openId] = {}); o[lc(who)] = (big(o[lc(who)] || 0) + big(amt)).toString(); };
  /// InvertedGhost.onBud (owner ruling 2026-10-03): EVERY entry's bud fee goes
  /// to the overarching IG world — LIVE: the IG fee (winner pot + poster share);
  /// WON: the challenge daily's bud fee (CommunityLoops, the open world's terms)
  /// or, without dailies, only the poster's owner share; unposted: the open
  /// world's dailies terms.
  IG_HOOK.onBud = (entryId) => {
    const W = rw(entryId), S2 = igS(), c = S2.ch[W.parent];
    if (!c) return false;
    if (c.winnerEntry === 0) {
      if (big(c.feeAmount) === 0n) return true;
      const got = pullErc(c.feeAsset, B.ADDR.invertedGhost, c.feeAmount);
      const cut = got * big(c.ownerFeeBps) / 10000n;
      if (cut) { owedAdd(W.parent, c.poster, cut); c.ownerEarned = (big(c.ownerEarned) + cut).toString(); }
      c.pot = (big(c.pot) + got - cut).toString();
      return true;
    }
    if (reg().dailies[num(W.parent)]) return false;   // the challenge daily (CommunityLoops.onBud)
    const share = big(c.feeAmount) * big(c.ownerFeeBps) / 10000n;
    if (share === 0n) return true;
    const got = pullErc(c.feeAsset, B.ADDR.invertedGhost, share);
    owedAdd(W.parent, c.poster, got); c.ownerEarned = (big(c.ownerEarned) + got).toString();
    return true;
  };
  IG_HOOK.commit = (w, slot) => {   // CommunityCampaign.commitGhostTrial
    const b = cbud(w, slot); if (!b || !b.exists) throw new Error('NoBud');
    if (b.certified) throw new Error('BudIsCertified'); if (b.pending) throw new Error('BudPending');
    const W = rw(w); if (!W.parent) throw new Error('NotGhostWorld');
    if (!ccTrialOpen(w, b)) throw new Error('TrialLocked');
    if (!igS().ch[W.parent]) throw new Error('NoGhost');
    b.trials++; b.pending = true; b.targetBlock = E.block + 4;
    return { status: '0x1' };
  };
  IG_HOOK.settle = (w, slot) => {   // CommunityCampaign.settleGhostTrial (the demo's seed block is always ready)
    const b = cbud(w, slot); if (!b || !b.pending) throw new Error('NoPending');
    const W = rw(w), c = igS().ch[W.parent], m = modeObj(W.mode);
    const h2h = c.kind === 2, barTicks = c.barTicks || 0;   // BRAIN races the clone; TIMED ghosts are solo vs barTicks
    const id = ccCarId(B.DEMO_ADDR, w, slot), gid = big(c.ghostCarId);
    let anyNN = B.CHAIN.getNNBrain(id).kind !== 0;
    if (h2h) anyNN = anyNN || B.CHAIN.getNNBrain(gid).kind !== 0;
    const seedBase = Number(kec([['str', 'CC.ghost'], ['u256', B.rnd32()], ['addr', B.DEMO_ADDR], ['u32', w], ['u8', slot], ['u32', b.trials]]) & 0xFFFFFFFFn);
    let wins = 0, total = 0;
    for (let r = 0; r < TRIAL_RACES; r++) {
      const seed = (seedBase + r * 977) >>> 0;
      const cfg = h2h ? K().applyMode({ raceEps: [TRIAL_EPS, TRIAL_EPS], maxTicks: W.maxTicks, nnExtInputs: anyNN, seed, duelGame: 1, noLearnMask: 3, noContactTiles: GHOST_NO_CONTACT_TILES }, m)
        : K().applyMode({ raceEps: [TRIAL_EPS], maxTicks: W.maxTicks, nnExtInputs: anyNN, seed }, m);
      const res = race(h2h ? [id, gid] : [id], W.trial, cfg);
      const sc = scoreOf(res, W, m);
      total += sc;
      if (h2h ? res.subjectRank === 0 : barTicks ? (res.subjectFinished && res.subjectSteps <= barTicks) : passesBar(m, sc * 10, W.bar)) wins++;
    }
    const mean = Math.floor(total * 10 / TRIAL_RACES);
    b.pending = false;
    let cert;
    if (barTicks) cert = wins === TRIAL_RACES;   // multiple of the best time, PER RACE
    else { cert = passesBar(m, mean, W.bar); if (h2h) cert = cert && wins >= GHOST_WINS_NEEDED; }
    if (cert) b.certified = true;
    const log = { address: B.ADDR.communityCampaign, topics: [T3.ghostTrial, padAddr(B.DEMO_ADDR), pad32(w)], args: [slot, b.trials, wins, mean, cert] };
    emit(log.address, log.topics, { args: log.args });
    if (cert) {   // InvertedGhost.onCertified
      const S2 = igS(), scored = S2.enrolled[w] && !S2.copied[w] && b.fromPet;
      if (scored) {
        (S2.certs[W.parent] = S2.certs[W.parent] || []).push({ entry: w, player: B.DEMO_ADDR, slot, budRaces: b.races, entryRaces: cc().trainRaces[w] || 0, attempt: b.trials, at: B.nowSec() });
        if (c.winnerEntry === 0) {
          Object.assign(c, { winnerEntry: w, winnerPlayer: B.DEMO_ADDR, winnerRaces: b.races, wonAt: B.nowSec() });
          const pot = big(c.pot), author = pot * 5000n / 10000n;
          owedAdd(W.parent, W.creator, author); owedAdd(W.parent, B.DEMO_ADDR, pot - author);
        }
      }
    }
    return { status: '0x1', logs: [log] };
  };
  function bestBy(openId, key) {
    const S2 = igS(); let r = [false, 0, ZERO, 0];
    for (const x of (S2.certs[openId] || [])) { if (S2.copied[x.entry]) continue; if (!r[0] || x[key] < r[3]) r = [true, x.entry, x.player, x[key]]; }
    return r;
  }
  CALL_HANDLERS.push((to, sel, types, args) => {
    const A = B.ADDR;
    if (to === A.engine && sel === IGS.validateScript) {
      // engine.validateScript (tuple RaceCfg in args[2]; the UI's demo path uses ENGINE.chain directly)
      return undefined;
    }
    if (to === A.communityCampaign && sel === '4e2fed2f') return [GHOST_WINS_NEEDED];
    if (to !== A.invertedGhost) return undefined;
    const S2 = igS(), w = num(args[0]), c = S2.ch[w];
    switch (sel) {
      case IGS.info: return c ? [true, c.poster, c.kind, c.par, c.feeAsset === 1 ? A.token : A.cdt, big(c.feeAmount), c.ownerFeeBps, big(c.pot), c.winnerEntry, c.winnerPlayer, c.winnerRaces, big(c.wonAt)]
        : [false, ZERO, 0, 0, ZERO, 0n, 0, 0n, 0, ZERO, 0, 0n];
      case IGS.ghostOf: return c ? [true, c.kind, big(c.ghostCarId)] : [false, 0, 0n];
      case IGS.ghostTrialOf: return c ? [true, c.kind, big(c.ghostCarId), c.barTicks || 0] : [false, 0, 0n, 0];
      case IGS.difficulty: return c ? [c.bestTicks || 0, c.multipleBps || 0, c.barTicks || 0] : [0, 0, 0];
      case IGS.live: return [!!c && c.winnerEntry === 0];
      case IGS.enrolled: return [!!S2.enrolled[w]];
      case IGS.copied: return [!!S2.copied[w]];
      case IGS.ticks: return [c ? c.ghostTicks : 0, c ? c.par : 0];
      case IGS.provenance: return c ? [c.sourceKind, c.sourceWorldId, c.sourceSlot, big(c.sourceCarId), big(c.postedAt)] : [0, 0, 0, 0n, 0n];
      case IGS.certCount: return [big((S2.certs[w] || []).length)];
      case IGS.certAt: { const x = (S2.certs[w] || [])[num(args[1])]; return [x.entry, x.player, x.slot, x.budRaces, x.entryRaces, x.attempt, big(x.at)]; }
      case IGS.fewestRaces: return bestBy(w, 'budRaces');
      case IGS.fewestEntry: return bestBy(w, 'entryRaces');
      case IGS.owed: return [big(((S2.owed[w] || {})[lc(args[1])]) || 0)];
      case IGS.brainOn: return [true];
      case IGS.ghostCarIdOf: return [ghostCarIdOf(w)];
    }
    return undefined;
  });
  SEND_HANDLERS.push((to, sel, types, args) => {
    if (to !== B.ADDR.invertedGhost) return undefined;
    switch (sel) {
      case IGS.post: return igPost(args[0], args[1], args[2]);
      case IGS.enroll: return igEnroll(args[0]);
      case IGS.claim: {
        const w = num(args[0]), o = igS().owed[w] || {}, amt = big(o[lc(B.DEMO_ADDR)] || 0);
        if (amt === 0n) throw new Error('NothingToClaim');
        o[lc(B.DEMO_ADDR)] = '0'; addBal(igS().ch[w].feeAsset, amt);
        return { status: '0x1' };
      }
    }
    return undefined;
  });

  // ================================================== phase 5: brackets (WagerEscrow)
  // Single-elimination tournaments on ENGINE.chain: create (stake / 2-8 seats /
  // tip bps / refund window), enter (burn + frozen clone), start, permissionless
  // settleMatch (cranker tip; tie -> bo3 duel of the clones), refund after the
  // window, cancel. BYTES balances: yours are the demo wallet; the local "bot"
  // accounts (eth_accounts) get their own ledger, funded by your transfers.
  const WES = {
    create: 'f7097742', enter: '086fce8c', start: '651ea943', settle: 'a09d0dce', refund: 'f491dbf7', cancel: '32432233',
    count: '6e2b2c7c', get: '1a5bd7fc', bracket: '3c85788e', matches: 'e60d585a', entrant: 'fb5ae96a',
    entrantCount: 'a8023c5a', refundAt: 'bb7ec3d6', content: '82f837ba', entered: '453548a5', rake: '21c9c44a',
    transfer: 'a9059cbb',
  };
  const WET = {
    matchSettled: '0xb4da1bac7eac4cfb464a203d299e36475f0cc053bffb7b823dd6fea0875127c2',
    tourSettled: '0xdd02c50dda3844dae7cd0f5f3776f066ce48aa6f2c0223fe156dcca86f67eb9f',
  };
  const WE_RAKE_BPS = 300, WE_SETTLE_DELAY = 4, WE_EVAL_EPS = 4, WE_TIER_TAG = 210, WE_MAX_TIP_TOTAL = 200;
  const WE_MIN_REFUND = 86400, WE_MAX_REFUND = 90 * 86400;
  const BOT_ADDRS = Array.from({ length: 7 }, (_, i) => '0xb07' + String(i + 1).padStart(37, '0'));
  let CUR_FROM = null;   // sendFrom context (a bot account); null = the demo wallet
  const sender = () => CUR_FROM || B.DEMO_ADDR;
  const isDemoWallet = (a) => lc(a) === lc(B.DEMO_ADDR);
  function we() { return E.we || (E.we = { tours: [], botBytes: {} }); }
  function bytesOf(a) { return isDemoWallet(a) ? big(B.bytes) : big(we().botBytes[lc(a)] || 0); }
  function bytesAdd(a, d) { if (isDemoWallet(a)) B.bytes = Number(big(B.bytes) + big(d)); else we().botBytes[lc(a)] = (bytesOf(a) + big(d)).toString(); }
  function burnBytes(a, amt) { if (bytesOf(a) < big(amt)) throw new Error('InsufficientBalance'); bytesAdd(a, -big(amt)); }
  const weMaxMatches = (n) => n - 1 + (n >= 7 ? 1 : 0);
  const wePaidPlaces = (n) => (n >= 7 ? 3 : n >= 5 ? 2 : 1);
  const frozenTourCarId = (id, idx) => kec([['str', 'WE.tour'], ['u256', id], ['u256', idx]]);
  function tour(id) { const t = we().tours[num(id)]; if (!t) throw new Error('BadState'); return t; }
  /// FieldGate.resolve (src/FieldGate.sol): the caller's OWN healthy pet
  /// (ref = tokenId) or OWN bud (source << 248 | world << 8 | slot).
  function weField(who, ref) {
    ref = big(ref);
    const src = Number(ref >> 248n);
    if (src === 0) {
      if (!isDemoWallet(who) || !B.isMyToken(ref)) throw new Error('NotYours');
      if (B.tokenHealth(ref) !== 3) throw new Error('NotRaceReady');
      return ref;
    }
    if (src > 2 || ((ref >> 40n) & ((1n << 208n) - 1n)) !== 0n) throw new Error('BadRef');
    const w = Number((ref >> 8n) & 0xFFFFFFFFn), slot = Number(ref & 0xFFn);
    let b;
    if (src === 1) b = isDemoWallet(who) ? bud(w, slot) : botBud(who, w, slot);
    else b = isDemoWallet(who) ? cbud(w, slot) : null;
    if (!b || !b.exists) throw new Error('NoBud');
    return src === 1 ? budCarId(who, w, slot) : ccCarId(who, w, slot);
  }
  // ---- dev-helper bots as real players (their own ledger; the UI's
  // botBudRef): faucet + approvals are free, a Genesis starter is a bot pet
  // (Genesis.mintStarter's op), budFromPet roots the bot's own W1 bud.
  const STARTER_MINTED = '0x521400fce44e0fe74750afca4ab39da234f69b04e068aa6468d5905939509b20';
  function bots() { const W = we(); return W.bots || (W.bots = { next: 0, pets: {}, buds: {} }); }
  function botBud(who, w, slot) { const b = bots().buds[`${lc(who)}:${w}:${slot}`]; return b ? { exists: true, certified: false, races: 0, trials: 0 } : null; }
  function botSend(to, sel, types, args) {
    if (!CUR_FROM || isDemoWallet(CUR_FROM)) return undefined;
    const A = B.ADDR, who = lc(CUR_FROM), BT = bots();
    if (to === A.usdc && (sel === SEL.approve || sel === SEL.mint)) return { status: '0x1' };
    if (to === A.genesis && sel === SEL.genMintStarter) {
      const line = num(args[0]), l = starterLine(line);
      if (line > 2) throw new Error('BadLine');
      if (!l) throw new Error('LineNotSet');
      const id = big(0xB0700000 + (++BT.next));
      const seed = B.rnd32();
      B.CHAIN.setBrainKind(id, l.kind, seed);
      B.CHAIN.breedBrains(big(l.carId), big(l.carId), id, seed, GENESIS_MUTATE_PCT, 100);
      persistBrain(id);
      BT.pets[id.toString()] = who;
      const log = { address: A.genesis, topics: [STARTER_MINTED, pad32(line), pad32(id), padAddr(who)] };
      return { status: '0x1', logs: [log] };
    }
    if (to === A.worldCampaign && sel === WSEL.wcBudFromPet) {
      const w = num(args[0]), slot = num(args[1]), pet = big(args[2]);
      if (BT.pets[pet.toString()] !== who) throw new Error('NotYourPet');
      if (!world(w) || !world(w).rootable) throw new Error('BadWorld');
      if (slot >= WC_SLOTS) throw new Error('BadSlot');
      const child = budCarId(who, w, slot);
      budLike(pet, child, num(args[3]));
      BT.buds[`${who}:${w}:${slot}`] = true;
      return { status: '0x1' };
    }
    return undefined;
  }
  function weResolve(worldId, trackId) {
    const wc = num(worldId) ? rw(worldId) : null;
    if (num(worldId) && !wc) throw new Error('NoWorld');
    const [author,, found] = publisherOf(trackId);
    return [wc ? wc.creator : ZERO, found ? author : ZERO];
  }
  function weSchedule(id, t, alive) {
    t.round++;
    t.matches = [];
    let i = 0;
    for (; i + 1 < alive.length; i += 2) t.matches.push({ a: alive[i], b: alive[i + 1], winner: 0, done: false, third: false });
    t.bye = i < alive.length ? alive[i] + 1 : 0;
    if (alive.length === 2 && t.semiA) t.matches.push({ a: t.semiA - 1, b: t.semiB - 1, winner: 0, done: false, third: true });
    t.left = t.matches.length;
    t.targetBlock = E.block + WE_SETTLE_DELAY;
  }
  function wePayRake(t, pot) {
    const rake = big(pot) * big(WE_RAKE_BPS) / 10000n;
    const ws = t.worldCreator === ZERO ? 0n : rake / 2n, ts = t.trackCreator === ZERO ? 0n : rake - rake / 2n;
    if (ws) bytesAdd(t.worldCreator, ws);
    if (ts) bytesAdd(t.trackCreator, ts);
    return ws + ts;
  }
  function weRace2(t, fA, fB, seed) {
    const c = t.content, ids = [fA, fB];
    const anyNN = B.CHAIN.getNNBrain(fA).kind !== 0 || B.CHAIN.getNNBrain(fB).kind !== 0;
    const cfg = { training: false, raceEps: [WE_EVAL_EPS, WE_EVAL_EPS], maxTicks: num(c[2]), seed: seed >>> 0, tierTag: WE_TIER_TAG,
      duelGame: num(c[11]), contentionMode: num(c[15]), noLearnMask: 3, nnExtInputs: anyNN, crateReward: num(c[4]), crateRewardTeam: !!c[12],
      dmHp: num(c[3]), hitReward: num(c[5]), hitPenalty: num(c[6]), harvestReward: num(c[7]), harvestRewardTeam: !!c[13],
      ripenTicks: num(c[8]), winCond: num(c[9]), winEventClass: num(c[10]), winEventTeam: !!c[14] };
    const res = B.CHAIN.runRace(B.ADDR.wagerEscrow, ids, trk(c[0]), cfg);
    B.setLastRaceFromChain(res);
    const lr = res.lastRace;
    if (num(c[9]) === 2) { const h = lr.harvests || [0, 0]; return h[0] === h[1] ? [0, true] : [h[0] > h[1] ? 0 : 1, false]; }
    if (num(c[3]) > 0) {
      const al = lr.dmAlive || [1, 1], hits = lr.dmHits || [0, 0], out = lr.dmOutTick || [0, 0];
      if (!!al[0] !== !!al[1]) return [al[0] ? 0 : 1, false];
      if (al[0] && al[1]) return hits[0] === hits[1] ? [0, true] : [hits[0] > hits[1] ? 0 : 1, false];
      return out[0] === out[1] ? [0, true] : [out[0] > out[1] ? 0 : 1, false];
    }
    return [res.subjectRank === 0 ? 0 : 1, false];
  }
  function weAdvance(id, t) {
    const ms = t.matches, hasThird = ms[ms.length - 1].third;
    const w = hasThird ? ms.length - 1 : ms.length;
    if (w === 1 && t.bye === 0) {
      const f = ms[0];
      t.places = [f.winner, f.winner === f.a ? f.b : f.a, hasThird ? ms[1].winner : 0];
      t.status = 3;
      const n = t.entrants.length, pot = big(t.stake) * big(n);
      const rake = wePayRake(t, pot);
      const paid = wePaidPlaces(n), tw = big(paid * (paid + 1) / 2), dist = pot - rake - big(t.tipsPaid);
      for (let k = 0; k < paid; k++) { const amt = dist * big(paid - k) / tw; if (amt) bytesAdd(t.entrants[t.places[k]].player, amt); }
      emit(B.ADDR.wagerEscrow, [WET.tourSettled, pad32(id)], { args: [n, pot, rake] });
      return;
    }
    const next = [];
    if (t.bye) next.push(t.bye - 1);
    for (let i = 0; i < w; i++) next.push(ms[i].winner);
    if (w === 2 && t.bye === 0 && t.entrants.length >= 7) {
      t.semiA = (ms[0].winner === ms[0].a ? ms[0].b : ms[0].a) + 1;
      t.semiB = (ms[1].winner === ms[1].a ? ms[1].b : ms[1].a) + 1;
    }
    weSchedule(id, t, next);
  }
  CALL_HANDLERS.unshift((to, sel, types, args) => {   // first: bot BYTES balances shadow the phase-3 ERC view
    const A = B.ADDR;
    if (to === A.token && sel === SEL.balanceOf && !isDemoWallet(args[0])) return [bytesOf(args[0])];
    if (to !== A.wagerEscrow) return undefined;
    switch (sel) {
      case WES.count: return [big(we().tours.length)];
      case WES.rake: return [WE_RAKE_BPS];
      case WES.get: { const t = tour(args[0]); return [t.creator, big(t.stake), t.max, t.entrants.length, t.status, big(t.targetBlock), t.worldCreator, t.trackCreator]; }
      case WES.bracket: { const t = tour(args[0]); return [[t.round, t.left, t.bye, t.tipBps, big(t.tipsPaid), t.places.slice()]]; }
      case WES.matches: return [tour(args[0]).matches.map(m => [m.a, m.b, m.winner, m.done, m.third])];
      case WES.entrantCount: return [big(tour(args[0]).entrants.length)];
      case WES.entrant: { const e = tour(args[0]).entrants[num(args[1])]; if (!e) throw new Error('Panic'); return [e.player, big(e.car), big(e.frozen)]; }
      case WES.refundAt: return [big(tour(args[0]).refundAt)];
      case WES.content: { const c = tour(args[0]).content.slice(); c[0] = big(c[0]); return [c]; }
      case WES.entered: return [!!tour(args[0]).entered[lc(args[1])]];
    }
    return undefined;
  });
  SEND_HANDLERS.push((to, sel, types, args) => {
    const A = B.ADDR;
    if (to === A.token && sel === WES.transfer) { burnBytes(sender(), args[1]); bytesAdd(args[0], big(args[1])); return { status: '0x1' }; }
    if (to !== A.wagerEscrow) return undefined;
    const W = we();
    switch (sel) {
      case WES.create: {
        const [c, stake, n, refundAfter, tipBps] = [Array.from(args[0]), big(args[1]), num(args[2]), num(args[3]), num(args[4])];
        if (refundAfter < WE_MIN_REFUND || refundAfter > WE_MAX_REFUND) throw new Error('BadRefundWindow');
        if (stake < 1n) throw new Error('BadStake');
        if (n < 2 || n > 8) throw new Error('TourFull');
        if (tipBps * weMaxMatches(n) > WE_MAX_TIP_TOTAL) throw new Error('BadTip');
        if (num(c[9]) !== 0 && num(c[9]) !== 2) throw new Error('BadContent');
        if (num(c[9]) === 2 && num(c[7]) === 0) throw new Error('BadContent');
        trk(c[0]);   // BadTrack: a track the demo can race
        const [wc, tc] = weResolve(c[1], c[0]);
        const id = W.tours.length;
        W.tours.push({ creator: sender(), stake: stake.toString(), max: n, openedAt: E.block, targetBlock: 0, status: 1,
          worldCreator: wc, trackCreator: tc, content: c.map(v => (typeof v === 'bigint' ? v.toString() : v)), tipBps,
          round: 0, left: 0, bye: 0, semiA: 0, semiB: 0, tipsPaid: '0', places: [0, 0, 0], entrants: [], entered: {}, matches: [],
          refundAt: B.nowSec() + refundAfter });
        return { status: '0x1' };
      }
      case WES.enter: {
        const id = num(args[0]), t = tour(id), who = sender();
        if (t.status !== 1) throw new Error('BadState');
        if (t.entrants.length >= t.max) throw new Error('TourFull');
        if (t.entered[lc(who)]) throw new Error('AlreadyEntered');
        const car = weField(who, args[1]), frozen = frozenTourCarId(id, t.entrants.length);
        burnBytes(who, t.stake);
        t.entered[lc(who)] = true;
        if (B.isMyToken(car)) ensurePetBrain(car);
        const kind = B.CHAIN.getNNBrain(car).kind, seed = Number(kec([['u256', big(args[2])], ['u256', id], ['u256', t.entrants.length]]) & 0xFFFFFFFFn);
        B.CHAIN.setBrainKind(frozen, kind, seed);
        B.CHAIN.breedBrains(car, car, frozen, seed, 0, 100);
        persistBrain(frozen);
        t.entrants.push({ player: who, car: car.toString(), frozen: frozen.toString() });
        return { status: '0x1' };
      }
      case WES.start: {
        const id = num(args[0]), t = tour(id);
        if (t.status !== 1) throw new Error('BadState');
        if (lc(sender()) !== lc(t.creator)) throw new Error('NotAParty');
        if (t.entrants.length < 2) throw new Error('TourNotEnough');
        t.status = 2;
        weSchedule(id, t, t.entrants.map((_, i) => i));
        return { status: '0x1' };
      }
      case WES.settle: {
        const id = num(args[0]), k = num(args[1]), t = tour(id);
        if (t.status !== 2) throw new Error('BadState');
        const m = t.matches[k]; if (!m) throw new Error('Panic');
        if (m.done) throw new Error('MatchDone');
        if (E.block <= t.targetBlock) E.block = t.targetBlock + 1;   // the demo's seed block is always mined
        const seed = kec([['u256', big(t.targetBlock) * 0x9e3779b1n + big(id)], ['u256', id], ['u8', t.round], ['u8', k]]);
        const es = t.entrants;
        let [widx, tie] = weRace2(t, big(es[m.a].frozen), big(es[m.b].frozen), Number(seed & 0xFFFFFFFFn));
        if (tie) widx = B.CHAIN.duelOnce(big(es[m.a].frozen), big(es[m.b].frozen), Number((seed >> 32n) & 0xFFFFFFFFn), num(t.content[11]), true, 0, 0, 3, 0, 0) ? 0 : 1;
        m.winner = widx === 0 ? m.a : m.b; m.done = true; t.left--;
        const tip = big(t.stake) * big(es.length) * big(t.tipBps) / 10000n;
        t.tipsPaid = (big(t.tipsPaid) + tip).toString();
        const log = { address: A.wagerEscrow, topics: [WET.matchSettled, pad32(id)], args: [t.round, k, m.winner, widx === 0 ? m.b : m.a, sender(), tip] };
        emit(log.address, log.topics, { args: log.args });
        if (t.left === 0) weAdvance(id, t);
        if (tip) bytesAdd(sender(), tip);
        return { status: '0x1', logs: [log] };
      }
      case WES.refund: {
        const id = num(args[0]), t = tour(id);
        if (t.status !== 1 && t.status !== 2) throw new Error('BadState');
        if (B.nowSec() < t.refundAt) throw new Error('NotRefundable');
        const pot = big(t.stake) * big(t.entrants.length), tip = pot * big(t.tipBps) / 10000n;
        t.tipsPaid = (big(t.tipsPaid) + tip).toString(); t.status = 4;
        const each = t.entrants.length ? (pot - big(t.tipsPaid)) / big(t.entrants.length) : 0n;
        for (const e of t.entrants) if (each) bytesAdd(e.player, each);
        if (tip) bytesAdd(sender(), tip);
        return { status: '0x1' };
      }
      case WES.cancel: {
        const t = tour(args[0]);
        if (t.status !== 1) throw new Error('BadState');
        if (lc(sender()) !== lc(t.creator)) throw new Error('NotAParty');
        t.status = 4;
        for (const e of t.entrants) bytesAdd(e.player, big(t.stake));
        return { status: '0x1' };
      }
    }
    return undefined;
  });
  LOG_ADDRS.push('demo-we');
  function sendFrom(from, to, sel, types, args) {
    CUR_FROM = from;
    try { return send(to, sel, types, args); } finally { CUR_FROM = null; }
  }

  return {
    init(bridge) { B = bridge; load(); ensureStarterBrains(); rehydrate(); },
    call, send, rpc, pullUsdc, sendFrom, botAccounts: () => BOT_ADDRS.slice(),
    wipe() { try { localStorage.removeItem(KEY); } catch (e) {} },
    // internals for the later-phase handlers in this file
    _: {
      get B() { return B; }, get E() { return E; }, save, persistBrain, emit, recordDailyFinisher,
      CALL_HANDLERS, SEND_HANDLERS, LOG_ADDRS, BUD_FEE, idKey,
    },
    // demo tools
    harvestYield(usdcWhole = 5) { const a = Math.floor(usdcWhole * 1e6); E.treasury.unassigned += a; E.treasury.reserved += a; save(); },
  };
})();
