'use strict';
/* ============================================================================
   DEMO BACKEND — a drop-in replacement for ui/rpc.js.
   Exposes the identical RPC surface (init / call / send / from / addr) but
   dispatches selectors to a local JS mirror of PocketGP.sol + QRaceEngine.sol,
   persisting to localStorage. Because the interface matches exactly, the demo
   runs ui/app.js UNMODIFIED — the demo and the on-chain game are the same UI.

   Every constant below mirrors PocketGP.sol / Deploy.s.sol. If you change one
   there, change it here.
   ========================================================================== */
const RPC = (() => {
  const SAVE_KEY = 'pocket-gp-demo-v1';

  // --- PocketGP.sol constants ---
  const SATIATION = [25 * 60, 60 * 60, 150 * 60];
  const SNACK_PRICE = [10, 15, 25];
  const SNACK_UPG_COST = [80, 250];
  const FOCUS_MULT_PCT = [100, 70, 50, 30];
  const FOCUS_COST = [70, 200, 500];
  const ALPHA_PPM = [100000, 130000, 160000, 200000];
  const TUTOR_COST = [100, 300, 700];
  // START_BYTES is GONE (owner ruling): the hatch grant was an arb vector on
  // the CDT pet purchase. Demo-tools' faucet (grant) remains a demo tool.
  const PAINT_PRICE = 25, NUM_PAINTS = 8;
  // Consumables (pit items) — mirror PocketGP.TONIC_PRICE / TREAD_PRICE.
  const TONIC_PRICE = 30, TREAD_PRICE = 45;

  // --- Deploy.s.sol tier config (tracks regenerated from the searched seeds) ---
  const TIER_CFG = [
    { key: 'ROOKIE', cols: 9,  rows: 9,  seed: 1,   braid: 1.0,  goo: 1, boost: 0, entry: 0,   purse: [25, 12, 5, 2],       rivalEps: 24 },
    { key: 'STREET', cols: 11, rows: 9,  seed: 13,  braid: 1.0,  goo: 2, boost: 1, entry: 10,  purse: [60, 28, 10, 4],      rivalEps: 6 },
    { key: 'PRO',    cols: 11, rows: 11, seed: 211, braid: 0.95, goo: 2, boost: 1, entry: 25,  purse: [150, 70, 25, 8],     rivalEps: 3 },
    { key: 'ELITE',  cols: 13, rows: 11, seed: 232, braid: 0.95, goo: 3, boost: 2, entry: 60,  purse: [400, 180, 60, 20],   rivalEps: 3 },
    { key: 'LEGEND', cols: 13, rows: 13, seed: 1,  braid: 0.9,  goo: 4, boost: 2, entry: 150, purse: [1000, 450, 150, 40], rivalEps: 2 },
  ];

  const SEL = {
    // TOKEN-KEYED gameplay (mirrors the converted PocketGP.sol): the pet
    // tokenId is arg0 of every gameplay selector. Values re-verified with
    // `cast sig` — they MUST match ui/app.js's SEL map exactly.
    createPet: 'd3816bac', rename: '3ec2d836', feed: 'f59dfdfb',
    buyUpgrade: '40356c01', buyPaint: '97a2a291', train: '10b0d81e', race: '772f51ec',
    getProgress: 'e11efa06', getTier: 'ca636054',
    tierCount: '96b55f7d', bytesBal: '90dc4870',
    getLastRace: 'fe9d2621', getBrain: '87693e38', brainStats: 'f13d059e',
    // QRaceEngine NN brain read path, served from ENGINE.chain (byte-exact).
    getNNBrain: 'a0f413f6', brainKind: 'acbcc6f0', nnQRow: 'ac4a9611',
    getTrack: '629058ca',
    clearHead: 'd16a9d67',
    leaderboard: '06daa8ca', challengeGhost: 'b3fb308d', runDaily: '673f47cc',
    rollDailyMaze: 'e8d14a9b', today: 'b74e452b', ghostWins: '3c1d37c3',
    ghostLosses: 'e1d976f0', ghostRaces: '8e180266', dailyClaimed: '38d384bd',
    ghostFoughtToday: 'cae05fc9', dailyTrackOf: 'a1111c10', trainBatch: '060ec31f',
    ghostMultPct: 'aa5f1a0b', weatherPct: 'feae3985',
    // Consumables: pit items (PocketGP buyTonic/buyTread/raceWithItems).
    buyTonic: '5f14fe94', buyTread: '8e58d32b', raceWithItems: 'c0a9e262',
    tonics: 'a287ba93', treads: 'de923faf',
    wsPublish: '0ec4e242', wsRace: '41281b12', wsPage: 'ebb9e69c', wsCheck: 'c6068b6b',
    wsCount: '06661abd', getRpsBrain: '8c852da8',
    // --- Wagers.sol (PvP + spectator betting) — token-native only ---
    cancelWager: '40e58ee5',
    bet: '8decaec0', settle: '8df82800', claim: '379607f5',
    // count 0x06661abd is handled inside the SEL.wsCount case (selector collision)
    getMatch: '3d092b3d', betOnA: '78f1f1ca', betOnB: '627692c4', claimedBet: '120aa877',
    // --- Tournament.sol (single-elim bracket) — token-native only ---
    cupCreate: '4ab2d84d', cupStart: 'be9a6555', advanceRound: '1ba9998b',
    cur: '4fe24251', entrantCount: '89f3beb6', aliveList: '04ce0b69', pendingMatches: '926626e2',
    tournamentId: 'f809ab43', registered: 'b2dd5c07',
    // --- PocketGP.sol daily wager ---
    runDailyWagered: '9fda8f6b', dailyMultPct: '6292b650',
    // --- Scouting + fielding (field a specific pet TOKEN, 70/30 split) ---
    setScoutable: '8d010852',                                        // PocketGP setScoutable(id,bool)
    openChallengeFor: 'b3b17591', acceptFor: '1b663e5e',            // Wagers (uint8,uint256,uint256)/(uint256,uint256)
    matchesGetter: '4768d4ef',                                       // Wagers.matches(uint256) auto-getter
    registerForToken: '81b56993', aliveFielders: '4faa2929',        // Tournament.sol
    // --- GhostPack.sol (the evolving endgame boss) ---
    moltReady: '45cc16f2', molt: '0f184001', championId: 'ae838961',
    packStats: '9291ab8e', memberIds: '2c42a466',
    gpGeneration: '17219522', gpAbsorbedSinceMolt: 'bf6fcda6',      // auto-getters
    ghostOpponent: '54ef83dd',                                       // PocketGP → pack champion
    // --- Commit-reveal Ghost seeding (challengeGhost commits; settleGhost races) ---
    settleGhost: '5eeb6e62', ghostCommits: '755848d2', brainCommitted: 'f9138dfb',
    // --- Stables / breeding — token-keyed reads (no activePet register) ---
    getPetByToken: '48768ea1', healthOfToken: '6a283b09', getPetCard: '68212829',
    scoutableToken: '670ba247', raceEpsOfToken: 'f52e3e06', ownerOfToken: 'c57ac5d6',
    nftOwnerOf: '6352211e', totalMinted: 'a2309ff8',
    listStud: '7be60762', delistStud: 'b3ac4ff9', breed: 'd9ecad7b',
    breedCdtFee: '0f2f1250', lineage: 'b1ccfb66', retired: '9152a319',
    studListed: '358fcde9', studFee: '441daca8', childCount: '5540d526',
    cdtAllowance: 'dd62ed3e', cdtApprove: '095ea7b3', petPrice: 'bd42115f',
  };

  const PLAYER_ID = 1;
  const GHOST_ID = 0x6057;
  // --- GhostPack.sol constants (the Ghost is now a PACK of 4 evolving brains) ---
  const PACK_SIZE = 4;
  const MOLT_CADENCE = 50;                     // absorbed races PER MEMBER between molts
  const EVAL_RACES = 6, EVAL_EPS = 3;          // eval race-off length + "race nerves" epsilon
  const PROBATION_MIN = 5, MUTATE_PCT = 15;    // child must finish >=5/6; 15% crossover mutation
  // member 0 keeps the legacy GHOST_ID so its trained brain carries over; members
  // 1..3 are derived (0x60570001..0x60570003) — mirrors GhostPack's constructor.
  const memberId = (i) => i === 0 ? GHOST_ID : (((GHOST_ID << 16) | i) >>> 0);
  const DAILY_REWARD = 40;
  const MAX_STAKE = 500;
  const GHOST_MULT_START_PCT = 180, GHOST_MULT_STEP_PCT = 20, GHOST_MULT_FLOOR_PCT = 100;
  const GHOST_SETTLE_DELAY = 4;   // mirrors PocketGP.GHOST_SETTLE_DELAY (re-arm stride)
  const PET_PRICE_CDT = 3;
  const PET_PRICE_USDC = 3_000_000;   // PocketGP.petPrice (6 dec) — charged from the practice USDC ledger
  const BREED_FEE_USDC = 2_000_000;   // Breeding.BREED_FEE
  const DEMO_ADDR = '0xDEC0DE0000000000000000000000000000000001';
  const ZERO_ADDR = '0x' + '0'.repeat(40);

  // --- Wagers.sol / Tournament.sol constants ---
  const WAGER_RAKE_BPS = 300;   // 3% PvP + spectator rake, burned
  const CUP_RAKE_BPS = 500;     // 5% tournament rake, burned
  const MIN_BET = 1;            // demo uses plain BYTES (1, not 1e18)
  // Fielded-duel / fielded-entry prize split: 70% fielder, 30% car owner.
  const OWNER_SHARE_BPS = 3000; // mirrors Wagers.OWNER_SHARE_BPS / Tournament.OWNER_SHARE_BPS
  // --- Workshop.sol track royalties ---
  const RACE_FEE = 2;           // racer burns this per community race
  const AUTHOR_SHARE = 1;       // author is minted this (net supply -1 = a sink)

  // Distinct pseudo-addresses so colliding selectors (count/wsCount both
  // 0x06661abd) can be routed by the `to` argument the UI already passes.
  const ADDR = {
    game: 'demo', engine: 'demo', trackManager: 'demo',
    workshop: 'demo-ws', wagers: 'demo-wagers', tournament: 'demo-cup',
    ghostPack: 'demo-pack',
    // Stage 4: the token-native contracts. Dispatch is by selector, so these
    // are just non-colliding labels the parlor's accessors resolve to.
    petLens: 'demo', petNFT: 'demo-nft', breeding: 'demo-breed', cdt: 'demo-cdt',
    // 2026-09-28 USDC fee flows + the campaign / community / IG / bracket
    // surfaces. The ERC-20 selectors collide across tokens (balanceOf/allowance/
    // approve), so these labels are what demo/net-campaign.js routes on — the
    // same `to` the UI passes on chain.
    usdc: 'demo-usdc', genesis: 'demo-genesis', treasury: 'demo-treasury',
    worldCampaign: 'demo-wc', mirrorChapter: 'demo-mc', worldLoops: 'demo-wl',
    worldRegistry: 'demo-wr', communityCampaign: 'demo-cc', communityLoops: 'demo-cl',
    invertedGhost: 'demo-ig', wagerEscrow: 'demo-we', token: 'demo-bytes',
    worldDailyMaze: 'demo-wdm', familyTracks: 'demo-ft',
  };
  // Bot-owned studs standing in the demo parlor. Fixed veteran bloodlines at
  // varied BYTES fees; their brains are pulled from the rival roster so a bred
  // foal really inherits a trained parent. Ids are assigned from S.stable.nextId.
  const STUD_DEFS = [
    { name: 'Old Man Minotaur', tier: 4, brainIdx: 0, fee: 60, races: 210, wins: 88 },
    { name: 'Sundae Sr.',       tier: 1, brainIdx: 1, fee: 15, races: 140, wins: 51 },
    { name: 'Nyoom the Elder',  tier: 2, brainIdx: 2, fee: 30, races: 175, wins: 63 },
  ];
  const studBotAddr = (i) => '0xB0757D' + String(i).padStart(34, '0');

  // Bot racer names per tier, taken from ui/app.js TIER_META rival rosters.
  // The 3 names line up 1:1 with RIVALS[tier]'s 3 brains, though we slot by
  // hash of name (below) so any name resolves to a real rival brain.
  const TIER_BOTS = [
    ['Putt-Putt', 'Sundae', 'Beep'],
    ['Vanta', 'Mochi', 'Diesel'],
    ['Karburetor', 'Nyoom', 'Tempest'],
    ['Mirage', 'Volt', 'Cascade'],
    ['The Minotaur', 'Ariadne', 'Axle Rose'],
  ];
  // Bots race under deterministic fake addresses ('you' is DEMO_ADDR). The UI
  // decodes a/b as addresses; a separate name lookup lives on each match.
  const botAddr = (i) => '0xB07' + String(i).padStart(37, '0');

  let TRACKS = [], RIVALS = [], S = null;
  let demoWarp = 0; // demo-only: seconds of simulated time skipped

  const nowSec = () => Math.floor(Date.now() / 1000) + demoWarp;
  const rnd32 = () => (Math.random() * 4294967296) >>> 0;

  function freshSave() {
    return {
      exists: false, name: '', paint: 0, paintsOwned: 1,
      fedTs: nowSec(), streak: 0, upgrades: [0, 0, 0],
      bytes: 0, trainRaces: 0, races: 0, wins: 0,   // NO hatch grant anymore
      // Pit-item inventory (PocketGP tonics/treads). Old saves lack these keys;
      // load() does Object.assign(freshSave(), parsed), so they normalize to 0.
      tonics: 0, treads: 0,
      // Finish-reliability record: a rolling 16-race window of league/daily
      // finishes (NOT training), bit 0 = most recent. Drives healthOf().
      recentFinishBits: 0, recentCount: 0,
      trophies: [0, 0, 0, 0, 0, 0, 0, 0], bestSteps: [0, 0, 0, 0, 0, 0, 0, 0],
      brain: [], lastRace: null, warp: 0, seedBase: (Math.random()*4294967296)>>>0,
      ghostBrain: [], ghostRaces: 0, ghostWins: 0, ghostLosses: 0,
      // The Ghost is a PACK of 4 brains (GhostPack.sol). Member 0 == the legacy
      // ghostBrain; members 1..3 start empty and fill in via round-robin absorb.
      ghostPack: {
        brains: [[], [], [], []], absorbedTotal: [0, 0, 0, 0], absorbedSinceMolt: 0,
        generation: 0, championIdx: 0, lastEval: [0, 0, 0, 0], nextMember: 0,
      },
      // Commit-reveal ghost challenge: {stake, multPct, tierIdx, opponentId,
      // pending} or null. The demo has no blocks, so targetBlock is 0 and
      // settleGhost is available immediately after the commit.
      ghostCommit: null,
      boards: [[], [], [], [], []], dailyClaimed: {}, ghostPaid: {}, dailyTracks: {},
      workshop: [], wsPublishedToday: {}, ghostTries: {}, cdt: 25,
      pursePaid: 0,
      // Wagers + Tournament state. matches: PvP + bracket races; bets: the
      // player's own spectator bets per match; claimed: player claim flags;
      // cup: the current bracket; dailyTries: runDailyWagered decay counter.
      arena: {
        matches: [], bets: {}, claimed: {}, cup: null,
        dailyTries: {}, nextBot: 0, cupId: 0,
        // bots: addr -> {name, tierIdx} registry so a fielded bot car resolves to
        // a rival brain; scoutOptOut: addr -> bool (PocketGP.scoutingOptOut inverse).
        bots: {}, scoutOptOut: {},
      },
      // Stables / breeding (stage 4). activeToken = the id of the pet `S`
      // currently represents (the one you race). stable holds everything
      // token-keyed: bot studs, your archived non-active pets, listings,
      // retirement + lineage. See normalizeStable().
      activeToken: 0,
      // foals: bot-stud progeny (id -> {name, wins, races, gen, owner}) so the
      // Progeny surface shows life on a fresh demo. childCount: per-token badge.
      stable: { nextId: 0, studs: {}, pets: {}, listed: {}, fee: {}, retired: {}, lineage: {}, foals: {}, childCount: {} },
    };
  }
  // Old saves predate S.arena (or predate fielding/scouting); fill in any missing
  // fields so they don't crash, and migrate the shapes that changed.
  function normalizeArena() {
    S.arena = Object.assign(
      { matches: [], bets: {}, claimed: {}, cup: null, dailyTries: {}, nextBot: 0, cupId: 0,
        bots: {}, scoutOptOut: {} },
      S.arena || {});
    // Matches gained carA/carB (default a/b = self-fielded) and trackId (= tier).
    for (const m of S.arena.matches) {
      if (m.carA === undefined) m.carA = m.aAddr;
      if (m.carB === undefined) m.carB = m.bAddr;
      if (m.trackId === undefined) m.trackId = m.tierIdx;
    }
    // The tournament's entrants/alive are now (fielder, car) pairs, not bare
    // addresses. An in-flight old-format bracket can't be migrated cleanly, so
    // abandon it rather than crash (a demo tournament is transient anyway).
    const c = S.arena.cup;
    if (c && Array.isArray(c.entrants) && c.entrants.length && typeof c.entrants[0] === 'string') {
      S.arena.cup = null;
    }
  }
  // Old saves predate the pack: seed member 0 from the legacy ghostBrain, members
  // 1..3 start empty (they fill in via absorb), and carry the legacy ghostRaces
  // onto member 0 so its cooling schedule is continuous. Rebuild the live PACK.
  function normalizePack() {
    const legacy = S.ghostBrain || [];
    S.ghostPack = Object.assign(
      { brains: [legacy, [], [], []], absorbedTotal: [S.ghostRaces || 0, 0, 0, 0],
        absorbedSinceMolt: 0, generation: 0, championIdx: 0, lastEval: [0, 0, 0, 0], nextMember: 0 },
      S.ghostPack || {});
    if (!Array.isArray(S.ghostPack.brains) || S.ghostPack.brains.length !== PACK_SIZE) {
      S.ghostPack.brains = [legacy, [], [], []];
    }
    PACK = S.ghostPack.brains.map(ENGINE.deserializeBrain);
    GHOST = PACK[0];   // member 0 == the legacy Ghost brain (kept for ghostBrain compat)
  }
  // ---- Stables / breeding (stage 4) -------------------------------------
  // Seed the bot studs (once) and adopt any pre-stage-4 pet as token #1 so old
  // saves keep working. Assigns ids from a single monotonic counter.
  function normalizeStable() {
    S.stable = Object.assign({ nextId: 0, studs: {}, pets: {}, listed: {}, fee: {}, retired: {}, lineage: {}, foals: {}, childCount: {} }, S.stable || {});
    if (Object.keys(S.stable.studs).length === 0) seedStuds();
    if (S.exists && !S.activeToken) S.activeToken = ++S.stable.nextId;   // legacy pet becomes a token
  }
  // 1-2 demo foals per veteran stud so the Progeny surface has life on a fresh
  // save — each with a real record (some winning) that justifies the stud fee.
  const FOAL_DEFS = [
    [{ name: 'Minotaur Jr.', races: 40, wins: 14 }, { name: 'Little Horns', races: 22, wins: 6 }],
    [{ name: 'Sundae Cone', races: 31, wins: 9 }],
    [{ name: 'Nyoom II', races: 55, wins: 21 }, { name: 'Zoomlet', races: 12, wins: 0 }],
  ];
  function seedStuds() {
    const studIds = [];
    STUD_DEFS.forEach((d, i) => {
      const id = ++S.stable.nextId;
      studIds.push(id);
      S.stable.studs[id] = { name: d.name, feeBytes: d.fee, tier: d.tier, brainIdx: d.brainIdx,
        races: d.races, wins: d.wins, gen: 0, owner: studBotAddr(i) };
    });
    // give each veteran a demo bloodline: bot-owned foals + lineage + counters.
    STUD_DEFS.forEach((d, i) => {
      const studId = studIds[i];
      const foals = FOAL_DEFS[i] || [];
      foals.forEach((f) => {
        const cid = ++S.stable.nextId;
        S.stable.foals[cid] = { name: f.name, races: f.races, wins: f.wins, gen: 1, owner: studBotAddr(i) };
        S.stable.lineage[cid] = { stud: studId, dam: 0, generation: 1 };
      });
      S.stable.childCount[studId] = foals.length;
    });
  }
  // Pet-level fields that travel with a token when you swap which pet is active.
  // Wallet-level fields (bytes, cdt, boards, ghost, arena, stable) stay put.
  const PET_FIELDS = ['name', 'paint', 'paintsOwned', 'fedTs', 'streak', 'upgrades',
    'trainRaces', 'races', 'wins', 'tonics', 'treads', 'recentFinishBits', 'recentCount',
    'trophies', 'bestSteps', 'seedBase', 'bred', 'lastRace', 'pursePaid', 'exists', 'graduated'];
  function snapshotActive() {
    const snap = { brain: ENGINE.serializeBrain(BRAIN) };
    for (const k of PET_FIELDS) snap[k] = Array.isArray(S[k]) ? S[k].slice() : S[k];
    snap.health = healthOf(DEMO_ADDR);   // freeze the badge for the parlor card
    return snap;
  }
  function restoreActive(snap) {
    for (const k of PET_FIELDS) if (k in snap) S[k] = Array.isArray(snap[k]) ? snap[k].slice() : snap[k];
    BRAIN = ENGINE.deserializeBrain(snap.brain || []);
  }
  function swapActive(id) {
    id = Number(id);
    if (id === S.activeToken) return;
    const target = S.stable.pets[id];
    if (!target) throw new Error('not your pet');
    S.stable.pets[S.activeToken] = snapshotActive();
    delete S.stable.pets[id];
    restoreActive(target);
    S.activeToken = id;
  }
  const isMyToken = (id) => Number(id) === S.activeToken || !!S.stable.pets[Number(id)];
  // The brain behind any token — active pet, an archived pet, or a bot stud.
  function tokenBrain(id) {
    id = Number(id);
    if (id === S.activeToken) return ENGINE.deserializeBrain(ENGINE.serializeBrain(BRAIN));
    if (S.stable.pets[id]) return ENGINE.deserializeBrain(S.stable.pets[id].brain || []);
    const st = S.stable.studs[id];
    if (st) { const r = RIVALS[st.tier] || RIVALS[0]; return r[st.brainIdx % r.length] || ENGINE.newBrain(); }
    return null;
  }
  function tokenOwner(id) {
    id = Number(id);
    if (isMyToken(id)) return DEMO_ADDR;
    if (S.stable.studs[id]) return S.stable.studs[id].owner;
    if (S.stable.foals[id]) return S.stable.foals[id].owner;
    return ZERO_ADDR;
  }
  function tokenPet(id) {
    id = Number(id);
    if (id === S.activeToken && S.exists)
      return { exists: true, name: S.name, paint: S.paint, trainRaces: S.trainRaces, races: S.races, wins: S.wins, bred: !!S.bred };
    const p = S.stable.pets[id];
    if (p) return { exists: true, name: p.name, paint: p.paint, trainRaces: p.trainRaces, races: p.races, wins: p.wins, bred: !!p.bred };
    const st = S.stable.studs[id];
    if (st) return { exists: true, name: st.name, paint: 0, trainRaces: 0, races: st.races, wins: st.wins, bred: false };
    const fo = S.stable.foals[id];
    if (fo) return { exists: true, name: fo.name, paint: 0, trainRaces: 0, races: fo.races, wins: fo.wins, bred: true };
    return { exists: false, name: '', paint: 0, trainRaces: 0, races: 0, wins: 0, bred: false };
  }
  function tokenHealth(id) {
    id = Number(id);
    if (S.stable.studs[id]) return 4;               // veteran studs — retired to stud
    if (S.stable.retired[id]) return 4;
    if (id === S.activeToken) return healthOf(DEMO_ADDR);
    const p = S.stable.pets[id];
    if (p) return p.retired ? 4 : (p.health || 0);
    const fo = S.stable.foals[id];
    if (fo) return fo.wins > 0 ? 3 : 2;             // winning foals read race-ready
    return 0;
  }
  function tokenLineage(id) {
    id = Number(id);
    const l = S.stable.lineage[id];
    return l ? [l.stud, l.dam, l.generation] : [0, 0, 0];
  }
  function totalMinted() {
    let mx = S.stable.nextId || 0;
    for (const k in S.stable.studs) mx = Math.max(mx, Number(k));
    for (const k in S.stable.pets) mx = Math.max(mx, Number(k));
    return Math.max(mx, S.activeToken || 0);
  }
  // Overwrite the ACTIVE pet's state with a freshly-bred foal (wallet-level
  // fields like bytes/cdt are untouched). Mirrors PocketGP.initBredPet: born
  // unnamed, bred flag set (cooled schedule), no race record, no START_BYTES.
  function resetToBredChild(childId, brain, stud, dam, gen) {
    S.exists = true; S.name = ''; S.paint = 0; S.paintsOwned = 1;
    S.fedTs = nowSec(); S.streak = 0; S.upgrades = [0, 0, 0];
    S.trainRaces = 0; S.races = 0; S.wins = 0; S.tonics = 0; S.treads = 0;
    S.recentFinishBits = 0; S.recentCount = 0;
    S.trophies = [0, 0, 0, 0, 0, 0, 0, 0]; S.bestSteps = [0, 0, 0, 0, 0, 0, 0, 0];
    S.seedBase = rnd32(); S.bred = true; S.lastRace = null; S.pursePaid = 0;
    BRAIN = brain; S.brain = ENGINE.serializeBrain(BRAIN);
    S.activeToken = childId;
    S.stable.lineage[childId] = { stud: Number(stud), dam: Number(dam), generation: gen };
  }
  function save() {
    S.brain = ENGINE.serializeBrain(BRAIN);
    GHOST = PACK[0];   // may have been re-bred by a molt
    S.ghostBrain = ENGINE.serializeBrain(GHOST);
    S.ghostPack.brains = PACK.map(ENGINE.serializeBrain);
    S.warp = demoWarp;
    try { localStorage.setItem(SAVE_KEY, JSON.stringify(S)); } catch (e) {}
  }
  let BRAIN = ENGINE.newBrain();
  let GHOST = ENGINE.newBrain();
  let PACK = [ENGINE.newBrain(), ENGINE.newBrain(), ENGINE.newBrain(), ENGINE.newBrain()];
  const DAILY_TRACKS = {};   // day -> built track (regenerated, not persisted)
  function load() {
    try {
      const raw = localStorage.getItem(SAVE_KEY);
      if (raw) {
        S = Object.assign(freshSave(), JSON.parse(raw));
        normalizeArena();
        BRAIN = ENGINE.deserializeBrain(S.brain);
        normalizePack();
        normalizeStable();
        demoWarp = S.warp || 0;
        return;
      }
    } catch (e) {}
    S = freshSave();
    BRAIN = ENGINE.newBrain();
    normalizePack();
    normalizeStable();
  }
  const dayIndex = () => Math.floor(nowSec() / 86400);
  /// mirrors PocketGP.weatherPct — added to EVERY car's race epsilon, never
  /// enters the state hash, so nothing has to be re-learned
  function weatherPct() {
    let h = 2166136261 >>> 0;
    const str = 'weather' + dayIndex();
    for (let i = 0; i < str.length; i++) { h ^= str.charCodeAt(i); h = Math.imul(h, 16777619) >>> 0; }
    const r = h % 100;
    return r < 40 ? 0 : r < 75 ? 4 : r < 95 ? 9 : 15;
  }
  /// mirrors PocketGP.ghostMultPct — the payout rate decays with each attempt
  /// that day, so "retry until you win" cannot be farmed
  function ghostMultPct() {
    const tries = S.ghostTries[dayIndex()] || 0;
    const dec = tries * GHOST_MULT_STEP_PCT;
    return dec + GHOST_MULT_FLOOR_PCT >= GHOST_MULT_START_PCT
      ? GHOST_MULT_FLOOR_PCT : GHOST_MULT_START_PCT - dec;
  }

  /// mirrors PocketGP.healthOf — FINISH-RELIABILITY, not speed class. Engine
  /// skill is bimodal (every converged brain finds the same racing line), so the
  /// only meaningful axis is whether a runner reliably FINISHES. Rated over the
  /// last up-to-16 recorded league/daily races (NOT training):
  ///   3 HEALTHY  — ≥75% finishes, ≥4 recorded
  ///   1 DUD      — ≥6 recorded, zero finishes, ≥60 trainRaces (a wrong loop)
  ///   2 MARGINAL — has a partial record but isn't yet healthy
  ///   0 UNRATED  — no recorded races yet
  /// Dispatched for ANY address: the player is the real record; bots are
  /// converged rival brains, so they are always HEALTHY; unknown addrs UNRATED.
  function healthOf(who) {
    if (who !== DEMO_ADDR) return S.arena.bots[who] ? 3 : 0;
    const n = Math.min(S.recentCount || 0, 16);
    let fin = 0;
    for (let i = 0; i < n; i++) if ((S.recentFinishBits >> i) & 1) fin++;
    if (n >= 4 && fin * 100 >= 75 * n) return 3;              // HEALTHY
    if (n >= 6 && fin === 0 && S.trainRaces >= 60) return 1;  // DUD
    if (n === 0) return 0;                                    // UNRATED
    return 2;                                                 // MARGINAL
  }
  /// Push one recorded league/daily race into the rolling 16-race window
  /// (bit 0 = most recent). Training races are never recorded.
  function recordFinish(finished) {
    S.recentFinishBits = ((S.recentFinishBits << 1) | (finished ? 1 : 0)) & 0xFFFF;
    if ((S.recentCount || 0) < 16) S.recentCount = (S.recentCount || 0) + 1;
  }

  // --- PocketGP.sol mood/epsilon mirrors ---
  function moodLevel() {
    const sat = SATIATION[S.upgrades[0]];
    const since = nowSec() - S.fedTs;
    if (since < sat) return S.streak >= 2 ? 4 : 3;
    if (since < 2 * sat) return 2;
    return 1;
  }
  function raceEpsPct() {
    const lvl = moodLevel();
    const base = lvl === 4 ? 2 : lvl === 3 ? 3 : lvl === 2 ? 7 : 12;
    let eps = Math.floor(base * FOCUS_MULT_PCT[S.upgrades[1]] / 100);
    if (lvl === 1) eps += 4;
    return Math.min(20, eps);
  }
  function trainEpsPct() {
    if (S.bred) return 20;   // bred foals train on the COOLED schedule (PocketGP.BRED_TRAIN_EPS)
    const drop = Math.floor(S.trainRaces * 4 / 10);
    return drop >= 75 ? 15 : 90 - drop;
  }
  const tierUnlocked = (i) => i === 0 || S.trophies[i - 1] > 0;

  // --- encode a finished race into the engine's play-by-play byte format ---
  function encodeRace(res, tierIdx, training, entrantIds) {
    const n = res.cars.length;
    const pbp = new Uint8Array((res.snapshots.length) * n * 3);
    let o = 0;
    for (const snap of res.snapshots) {
      for (const c of snap) {
        pbp[o++] = c.x;
        pbp[o++] = c.y;
        pbp[o++] = (c.finished ? 1 : 0) | (c.stuck ? 2 : 0) | (c.hitWall ? 4 : 0) | ((c.lastAction & 3) << 4);
      }
    }
    const idxOf = (carId) => entrantIds.indexOf(carId);
    const rps = [];
    res.events.forEach((evs, tick) => {
      for (const e of evs) if (e.type === 'rps') rps.push(tick & 0xff, idxOf(e.winner), idxOf(e.loser));
    });
    const rankIdx = new Uint8Array(res.rankings.map(idxOf));
    const steps = res.cars.map(c => c.steps);
    const finishedFlags = new Uint8Array(res.cars.map(c => (c.finished ? 1 : 0)));
    return {
      tierTag: tierIdx, training, ticks: res.ticks, numCars: n,
      subjectRank: rankIdx.indexOf(0),
      pbp: Array.from(pbp), rps, rankIdx: Array.from(rankIdx), steps,
      finishedFlags: Array.from(finishedFlags),
      // RaceReplay render-mode tail: a legacy-twin race arms no L2 mode, and the
      // chain's buildMode reports the DEFAULT ripen timer for every such race.
      modeFlags: 0, ripenTicks: ENGINE.chain.constants.DEFAULT_RIPEN_TICKS,
      replayHash: ENGINE.chain.replayHash(pbp, rps),
    };
  }
  /// ENGINE.chain result -> the same S.lastRace shape. The replay bytes, rank
  /// order, modeFlags/ripenTicks and replayHash are exactly what QRaceEngine
  /// would emit/store for this race (byte-exact core, see test/demo-parity.js).
  function encodeChainRace(res) {
    const lr = res.lastRace, rp = res.replay;
    return {
      tierTag: lr.tierTag, training: lr.training, ticks: lr.ticks, numCars: lr.numCars,
      subjectRank: lr.subjectRank, pbp: Array.from(rp.pbp), rps: Array.from(rp.rps),
      rankIdx: lr.rankIdx.slice(), steps: lr.steps.slice(), finishedFlags: lr.finishedFlags.slice(),
      modeFlags: rp.modeFlags, ripenTicks: rp.ripenTicks, replayHash: lr.replayHash,
    };
  }
  // Mirrors the 2026-09-01 QRaceEngine surface: replay bytes moved out of the
  // tuple into the RaceReplay event; slot 5 is now the replayHash commitment —
  // keccak256(abi.encode(pbp, rps)), computed with ENGINE.chain's keccak (older
  // saves without it are hashed lazily).
  function lastRaceTuple() {
    const lr = S.lastRace;
    if (!lr) return [0, false, 0, 0, 0, 0n, new Uint8Array(0), [], new Uint8Array(0)];
    if (!lr.replayHash) lr.replayHash = ENGINE.chain.replayHash(lr.pbp || [], lr.rps || []);
    return [lr.tierTag, lr.training, lr.ticks, lr.numCars, lr.subjectRank, BigInt(lr.replayHash),
            Uint8Array.from(lr.rankIdx), lr.steps, Uint8Array.from(lr.finishedFlags)];
  }

  // While a ghost commit is pending, THAT pet's brain is FROZEN (PocketGP
  // brainCommitted): once the seed is public a mutable Q-table would let the
  // player perturb-and-resimulate until a known seed wins. Per-PET now — the
  // wallet's other pets keep playing. train/trainBatch/clearHead gate here
  // AFTER swapActive, so the check is against the (now-active) target pet.
  function assertBrainNotCommitted() {
    if (S.ghostCommit && S.ghostCommit.pending
        && Number(S.ghostCommit.petToken || 0) === Number(S.activeToken))
      throw new Error('ghost challenge pending — settle it first');
  }
  // Retired-to-stud pets are INERT: brain frozen (train/clearHead revert), zero
  // payouts, and the wagered daily is barred (mirrors PocketGP.PetRetired).
  const isActiveRetired = () => tokenHealth(S.activeToken) === 4;
  function assertNotRetired() {
    if (isActiveRetired()) throw new Error('retired to stud — its brain is the bloodline product, sealed forever');
  }
  /// Token-keyed entry guard: the pet must be OWNED (mirrors _own/NotOwner),
  /// then it becomes the live S-slot pet for this dispatch.
  function demandMyPet(id) {
    id = Number(id);
    if (!isMyToken(id)) throw new Error('not your pet');
    swapActive(id);
  }

  // --- race execution (mirrors PocketGP.train / PocketGP.race) ---
  function doTrain(tierIdx) {
    if (S.graduated) throw new Error('PetGraduated: a Genesis starter is certified stock (frozen); bud it into a world instead');
    assertBrainNotCommitted();
    assertNotRetired();   // a frozen brain makes training a no-op — revert
    if (!tierUnlocked(tierIdx)) throw new Error('tier locked');
    // Training seeds walk a STRUCTURED sequence (base + n*137), not pure
    // randomness. Measured on the rookie track at the intended budget:
    // structured 15/15 brains converge, random only 10/15 — random per-race
    // seeds leave the brain stuck in a loop ~1 run in 3. Deterministic also
    // means a pet's training is reproducible from its seedBase.
    const res = ENGINE.simulateRace(TRACKS[tierIdx], [{ id: PLAYER_ID, brain: BRAIN }], {
      training: true, epsilon: trainEpsPct() / 100, intPct: trainEpsPct(), enableDecay: true,
      alpha: ALPHA_PPM[S.upgrades[2]] / 1e6,
      seed: ((S.seedBase + S.trainRaces * 137) >>> 0),
    });
    S.trainRaces++;
    S.lastRace = encodeRace(res, tierIdx, true, [PLAYER_ID]);
    trainGhost(TRACKS[tierIdx]);
    save();
  }
  // GhostPack.absorb — the pack learns from community training round-robin: each
  // practice run feeds ONE member (nextMember cursor), its exploration cooling on
  // that member's own lifetime absorbed count. Mirrors GhostPack.absorb().
  function trainGhost(track) {
    const gp = S.ghostPack;
    const idx = gp.nextMember % PACK_SIZE;
    const drop = Math.floor(gp.absorbedTotal[idx] * 4 / 10);
    const pct = drop >= 75 ? 15 : 90 - drop;
    ENGINE.simulateRace(track, [{ id: memberId(idx), brain: PACK[idx] }], {
      training: true, epsilon: pct / 100, intPct: pct, enableDecay: true,
      seed: ((memberId(idx) + gp.absorbedTotal[idx] * 137) >>> 0),
    });
    gp.absorbedTotal[idx]++;
    gp.absorbedSinceMolt++;
    gp.nextMember = (idx + 1) % PACK_SIZE;
    S.ghostRaces++;   // lifetime total across the whole pack (legacy ghostRaces view)
  }

  // --- GhostPack molt: eval → cull worst → breed from the two best → probation ---
  const evalSeed = (slot) => (5000 + slot * 7919 + S.ghostPack.generation * 104729) >>> 0;
  /// EVAL_RACES solo non-training races @ EVAL_EPS, count finishes. Mirrors
  /// GhostPack._evalFinishes (distinct deterministic seeds seedBase + r*977).
  function evalMember(brain, id, track, seedBase) {
    let f = 0;
    for (let r = 0; r < EVAL_RACES; r++) {
      const res = ENGINE.simulateRace(track, [{ id, brain }], {
        training: false, raceEpsilons: new Map([[id, EVAL_EPS / 100]]), seed: ((seedBase + r * 977) >>> 0),
      });
      const me = res.cars.find(c => c.id === id);
      if (me && me.finished) f++;
    }
    return f;
  }
  /// Crossover + mutation — mirrors QRaceEngine.breedBrains / _inheritRows EXACTLY
  /// (the demo engine has no breedBrains, so it is reimplemented here): pass 1 is
  /// A's states coin-flipped against B where both know the state; pass 2 is B-only
  /// states; 15% of rows get one action nudged ±10 (clamped int8). Parent Q-rows
  /// are cloned, never mutated in place.
  function breedBrainsJS(parentA, parentB, seed, mutatePct) {
    const child = new Map();
    const mutate = (q, h) => {
      const ms = ENGINE.mixSeed((seed ^ 0xBEEF) >>> 0, h);
      if (mutatePct > 0 && ENGINE.pseudoRandom(ms, 100) < mutatePct) {
        const a = ENGINE.pseudoRandom(ms >>> 8, 4);
        let v = q[a] + ENGINE.pseudoRandom(ms >>> 16, 21) - 10;
        if (v > 127) v = 127; if (v < -128) v = -128;
        q[a] = v;
      }
      return q;
    };
    for (const [h, qa] of parentA.entries()) {   // pass 1: A's states (coin-flip vs B)
      const q = (parentB.has(h) && ENGINE.pseudoRandom(ENGINE.mixSeed(seed >>> 0, h), 2) !== 0)
        ? parentB.get(h).slice() : qa.slice();
      child.set(h, mutate(q, h));
    }
    for (const [h, qb] of parentB.entries()) {   // pass 2: B-only states
      if (parentA.has(h)) continue;
      child.set(h, mutate(qb.slice(), h));
    }
    return child;
  }
  /// Mirrors GhostPack.molt(trackId). Permissionless once cadence is reached; the
  /// eval is an objective solo race-off with no caller discretion. trackId is
  /// accepted loosely (tier index → TRACKS), as in the other demo dispatches.
  function moltPack(trackId) {
    const gp = S.ghostPack;
    if (gp.absorbedSinceMolt < MOLT_CADENCE * PACK_SIZE) throw new Error('not ready');
    const track = TRACKS[trackId] || TRACKS[0];
    // 1) score every member
    const sc = [];
    for (let i = 0; i < PACK_SIZE; i++) { sc[i] = evalMember(PACK[i], memberId(i), track, evalSeed(i)); gp.lastEval[i] = sc[i]; }
    // 2) champion = best; cull = worst; second = best of the rest (champion never culled under ties)
    let bestI = 0;
    for (let i = 1; i < PACK_SIZE; i++) if (sc[i] > sc[bestI]) bestI = i;
    let secondI = bestI === 0 ? 1 : 0, worstI = bestI === 0 ? 1 : 0;
    for (let i = 0; i < PACK_SIZE; i++) {
      if (i === bestI) continue;
      if (sc[i] > sc[secondI]) secondI = i;
      if (sc[i] < sc[worstI]) worstI = i;
    }
    // 3) breed the culled slot from the two best (crossover + 15% mutation)
    let child = breedBrainsJS(PACK[bestI], PACK[secondI], rnd32(), MUTATE_PCT);
    // 4) probation: 17-25% of children are broken, so a fresh child must finish
    //    >= PROBATION_MIN of EVAL_RACES, else it is replaced by a champion clone.
    const childF = evalMember(child, memberId(worstI), track, evalSeed(PACK_SIZE));
    const passed = childF >= PROBATION_MIN;
    if (!passed) child = breedBrainsJS(PACK[bestI], PACK[bestI], rnd32(), 0);   // mutation-free clone
    PACK[worstI] = child;   // same member id; absorbedTotal (cooling) is NOT reset, per GhostPack.molt
    gp.lastEval[worstI] = passed ? childF : sc[bestI];
    gp.championIdx = bestI;
    gp.absorbedSinceMolt = 0;
    gp.generation++;
    GHOST = PACK[0];
  }

  function submitTime(tierIdx, steps) {
    const b = S.boards[tierIdx];
    const mine = b.find(e => e.who === 'you');
    if (mine) { if (mine.steps <= steps) return; mine.steps = steps; }
    else b.push({ who: 'you', steps });
    // demo-only flavour: a few synthetic rivals so the board is not just you.
    // They are REGISTERED BOTS (addresses + names + brains), so the scout
    // drawer can research and field them straight off the leaderboard.
    if (!b.some(e => e.who !== 'you')) {
      const par = TRACKS[tierIdx].fastestTickTime;
      for (let i = 0; i < 3; i++) {
        const bot = newBot(tierIdx);
        b.push({ who: bot.addr, steps: par + 1 + i * 2 });
      }
    }
    b.sort((x, y) => x.steps - y.steps);
    if (b.length > 10) b.length = 10;
  }

  // ---- workshop: player-built tracks ----------------------------------
  const WS_TRACKS = {};      // idx -> built track (rebuilt from tiles on demand)
  const MAX_ALIAS_PCT = 25;

  /// The chain path hands Solidity real bytes; in the demo the UI's '0x…'
  /// string arrives verbatim, so normalise both to a byte array.
  function toBytes(v) {
    if (typeof v !== 'string') return v;
    const hex = v.startsWith('0x') ? v.slice(2) : v;
    const out = new Uint8Array(hex.length / 2);
    for (let i = 0; i < out.length; i++) out[i] = parseInt(hex.substr(i * 2, 2), 16);
    return out;
  }
  function toName(v) {
    if (typeof v !== 'string') return String(v);
    const hex = v.startsWith('0x') ? v.slice(2) : v;
    let out = '';
    for (let i = 0; i < hex.length; i += 2) {
      const c = parseInt(hex.substr(i, 2), 16);
      if (c) out += String.fromCharCode(c);
    }
    return out || 'Untitled';
  }

  function tilesToGrid(tiles, w, h) {
    const grid = [];
    for (let y = 0; y < h; y++) {
      const row = [];
      for (let x = 0; x < w; x++) {
        const b = tiles[y * w + x];
        row.push({ wall: !!(b & 1), sticky: !!(b & 2), finish: !!(b & 4), start: !!(b & 8),
                   speed: Math.max(1, b >> 4), damage: 0 });
      }
      grid.push(row);
    }
    return grid;
  }
  function wsTrack(idx) {
    if (!WS_TRACKS[idx]) {
      const e = S.workshop[idx];
      WS_TRACKS[idx] = ENGINE.buildTrack(tilesToGrid(e.tiles, e.w, e.h), 'WS' + idx, 800 + idx);
    }
    return WS_TRACKS[idx];
  }

  // ---- byte-exact chain core (ENGINE.chain) for creator content ------------
  // Workshop tracks are CREATOR content: they may carry P2/P3/L2 bytes (crate
  // 0xF0/0xF1, hurdle 0xE0, plot 0xD0, item 0x90 / deposit 0xA0, reserved
  // 0x50..0xC0) that the legacy twin above cannot represent (tilesToGrid reads
  // a hurdle as a speed-14 boost). They therefore validate and race on
  // ENGINE.chain — the byte-exact QRaceEngine/TrackManager port verified by
  // test/DemoParity.t.sol + test/demo-parity.js — so getTrack serves the RAW
  // bytes the UI's L2 renderer expects and the race is the one the chain runs
  // (Workshop.race: 2 cars, D17 Lane Blotto duels, eps [pet, 3]). Tier / daily /
  // ghost / arena races stay on the legacy twin (the shipped rival roster was
  // tuned there); tabular brains are the SAME Map<hash,int8[4]> in both cores.
  const CHAIN = ENGINE.chain.createEngine();
  const WS_CHAIN = {};       // tile-content key -> chain trackId in CHAIN (rebuilt on demand)
  function wsChainTrack(idx) {
    const e = S.workshop[idx];
    const key = e.w + 'x' + e.h + ':' + e.tiles.join(',');   // content-keyed: survives a save reset
    if (WS_CHAIN[key] === undefined) WS_CHAIN[key] = CHAIN.addTrack(e.w, e.h, e.tiles);
    return WS_CHAIN[key];
  }
  /// Mirrors src/MazeGen.sol Learnability.{stateHash,aliasCap,aliasPct} exactly
  /// (the paint-aware fix that HAS landed on-chain): paint byte 0x00 hashes as a
  /// distinct observation (flag 6), the cap is 40 when the track carries BOTH a
  /// road byte (0x10) and a paint byte (0x00) else 25, and two cells only alias
  /// when they share a hash AND their optimal-move SETS are disjoint. Operates
  /// on raw tile bytes so it matches the chain — NOT ENGINE.generateStateHash,
  /// which omits the paint flag. Keep in lockstep with the on-chain gate and
  /// with ui/app.js aliasStateHash. Returns { pct, cap }.
  const AL_DIRS = [[0, -1], [0, 1], [-1, 0], [1, 0]];
  function aliasStateHashBytes(tiles, w, h, x, y) {
    let key = 0;
    for (let i = 0; i < 4; i++) {
      let tx = x, ty = y;
      if (i === 0) ty -= 1; else if (i === 1) ty += 1; else if (i === 2) tx -= 1; else tx += 1;
      let flag;
      if (tx < 0 || ty < 0 || tx >= w || ty >= h) flag = 0;
      else {
        const bt = tiles[ty * w + tx];
        if (bt & 1) flag = 0;
        else if (bt & 2) flag = 1;
        else if ((bt >> 4) >= 3) flag = 2;
        else if (bt & 4) flag = 3;
        else if ((bt >> 4) === 0) flag = 6;
        else flag = 4;
      }
      key |= flag << (i * 4);
    }
    return key >>> 0;
  }
  function aliasBytes(tiles, w, h) {
    const n = w * h;
    const dist = new Array(n).fill(Infinity);
    const q = [];
    for (let i = 0; i < n; i++) if (tiles[i] & 4) { dist[i] = 0; q.push(i); }
    for (let qi = 0; qi < q.length; qi++) {
      const cur = q[qi], cx = cur % w, cy = (cur / w) | 0;
      for (const [dx, dy] of AL_DIRS) {
        const nx = cx + dx, ny = cy + dy;
        if (nx < 0 || ny < 0 || nx >= w || ny >= h) continue;
        const ni = ny * w + nx;
        if ((tiles[ni] & 1) || dist[ni] !== Infinity) continue;
        dist[ni] = dist[cur] + 1; q.push(ni);
      }
    }
    let hasRoad = false, hasPaint = false;
    for (let i = 0; i < n; i++) { if (tiles[i] === 0x10) hasRoad = true; else if (tiles[i] === 0x00) hasPaint = true; }
    const cap = (hasRoad && hasPaint) ? 40 : 25;
    const idxs = [], hashes = [], masks = [];
    for (let i = 0; i < n; i++) {
      if ((tiles[i] & 1) || (tiles[i] & 4) || dist[i] === Infinity) continue;
      const cx = i % w, cy = (i / w) | 0;
      let bd = dist[i];
      for (const [dx, dy] of AL_DIRS) {
        const nx = cx + dx, ny = cy + dy;
        if (nx < 0 || ny < 0 || nx >= w || ny >= h) continue;
        const ni = ny * w + nx;
        if (tiles[ni] & 1) continue;
        if (dist[ni] < bd) bd = dist[ni];
      }
      if (bd >= dist[i]) continue;
      let mask = 0;
      for (let k = 0; k < 4; k++) {
        const nx = cx + AL_DIRS[k][0], ny = cy + AL_DIRS[k][1];
        if (nx < 0 || ny < 0 || nx >= w || ny >= h) continue;
        const ni = ny * w + nx;
        if (tiles[ni] & 1) continue;
        if (dist[ni] === bd) mask |= (1 << k);
      }
      idxs.push(i); hashes.push(aliasStateHashBytes(tiles, w, h, cx, cy)); masks.push(mask);
    }
    const m = idxs.length;
    if (!m) return { pct: 100, cap };
    let conflicted = 0;
    for (let i = 0; i < m; i++) for (let j = 0; j < m; j++) {
      if (i === j) continue;
      if (hashes[i] === hashes[j] && (masks[i] & masks[j]) === 0) { conflicted++; break; }
    }
    return { pct: Math.round(conflicted * 100 / m), cap };
  }

  function dailyTrack() {
    const d = dayIndex();
    if (!DAILY_TRACKS[d]) {
      // same shape as MazeGen.sol: 11x11, high braid, 3 goo, 2 boost
      let seed = 0;
      const key = 'maze-runners-daily' + d;
      for (let i = 0; i < key.length; i++) seed = ((seed * 31 + key.charCodeAt(i)) >>> 0);
      const grid = ENGINE.generateMaze(11, 11, seed, { braid: 0.85, goo: 3, boost: 2 });
      DAILY_TRACKS[d] = ENGINE.buildTrack(grid, 'DAILY ' + d, 900 + (d % 100));
    }
    return DAILY_TRACKS[d];
  }

  // You fight the pack's CHAMPION member (GhostPack.championId), not a fixed
  // brain — challengeGhost + workshop/daily head-to-heads all route through here.
  // `oppIdOverride` lets settleGhost race the opponent SNAPSHOTTED at commit
  // time (a mid-flight molt must not swap the matchup, per GhostCommit).
  const memberSlotOf = (id) => id === GHOST_ID ? 0 : (id & 0xffff) % PACK_SIZE;
  function headToHead(track, tierIdx, tag, oppIdOverride) {
    const oppId = oppIdOverride !== undefined ? oppIdOverride : memberId(S.ghostPack.championIdx % PACK_SIZE);
    const slot = memberSlotOf(oppId);
    const ids = [PLAYER_ID, oppId];
    const eps = new Map([[PLAYER_ID, raceEpsPct() / 100], [oppId, 0.03]]);
    const res = ENGINE.simulateRace(track, [
      { id: PLAYER_ID, brain: BRAIN }, { id: oppId, brain: PACK[slot] },
    ], { training: false, raceEpsilons: eps, seed: rnd32() });
    S.lastRace = encodeRace(res, tag, false, ids);
    return res;
  }

  /// Workshop.race on the byte-exact chain core: the caller's pet vs the Ghost
  /// pack champion, eps [pet nerves, 3], D17 Lane Blotto duels, tierTag 201,
  /// retired pets race with a frozen duel brain (noLearnMask bit 0). Tabular
  /// brains are bound by reference (non-training: nothing is written back).
  function wsChainRace(idx) {
    const oppId = memberId(S.ghostPack.championIdx % PACK_SIZE);
    const slot = memberSlotOf(oppId);
    CHAIN.setTabular(PLAYER_ID, BRAIN);
    CHAIN.setTabular(oppId, PACK[slot]);
    const res = CHAIN.runRace(DEMO_ADDR, [PLAYER_ID, oppId], wsChainTrack(idx), {
      training: false, raceEps: [raceEpsPct(), 3], seed: rnd32(), tierTag: 201, duelGame: 1,
      noLearnMask: isActiveRetired() ? 1 : 0,
    });
    S.lastRace = encodeChainRace(res);
    return { cars: res.cars.map(c => ({ id: Number(c.id), finished: c.finished, steps: c.steps })) };
  }

  /// Mirror of PocketGP._epsWithConditions: mood-nerves + today's weather, minus
  /// whatever items the player spends. A Tread zeroes the (player-facing) weather;
  /// a Tonic shaves 3 off the total (floored to 0). Each is consumed only if owned,
  /// exactly like the contract's `> 0` guards. Returns the player's race eps (%),
  /// having mutated S.tonics / S.treads.
  function epsWithConditions(useTonic, useTread) {
    let eps = raceEpsPct();
    let w = weatherPct();
    if (useTread && S.treads > 0) { S.treads--; w = 0; }
    eps += w;
    if (useTonic && S.tonics > 0) { S.tonics--; eps = eps > 3 ? eps - 3 : 0; }
    return Math.min(25, eps);
  }

  function doRace(tierIdx, useTonic = false, useTread = false) {
    if (!tierUnlocked(tierIdx)) throw new Error('tier locked');
    const cfg = TIER_CFG[tierIdx];
    if (S.bytes < cfg.entry) throw new Error('insufficient bytes');
    S.bytes -= cfg.entry;

    const ids = [PLAYER_ID, 0xA000 + tierIdx * 16, 0xA001 + tierIdx * 16, 0xA002 + tierIdx * 16];
    const entrants = [{ id: ids[0], brain: BRAIN }].concat(
      RIVALS[tierIdx].map((b, j) => ({ id: ids[1 + j], brain: b })));
    // Rivals always feel the full weather; only the player's eps carries items.
    const w = weatherPct();
    const eps = new Map([[ids[0], epsWithConditions(useTonic, useTread) / 100]]);
    for (let j = 0; j < 3; j++) eps.set(ids[1 + j], Math.min(25, cfg.rivalEps + w) / 100);

    const res = ENGINE.simulateRace(TRACKS[tierIdx], entrants, {
      training: false, raceEpsilons: eps, seed: rnd32(),
    });
    const lr = encodeRace(res, tierIdx, false, ids);
    S.lastRace = lr;
    const rank = lr.subjectRank;
    // pays for WINNING, once — a loss must not consume the payout
    const mask = 1 << tierIdx;
    if (rank === 0 && (S.pursePaid & mask) === 0) { S.pursePaid |= mask; S.bytes += cfg.purse[0]; }
    S.races++;
    if (rank === 0) { S.wins++; S.streak++; S.trophies[tierIdx]++; }
    else S.streak = 0;
    const me = res.cars.find(c => c.id === PLAYER_ID);
    if (me.finished && (S.bestSteps[tierIdx] === 0 || me.steps < S.bestSteps[tierIdx])) {
      S.bestSteps[tierIdx] = me.steps;
    }
    if (me.finished) submitTime(tierIdx, me.steps);
    recordFinish(me.finished);   // league race counts toward the finish record
    save();
  }

  // ---- Wagers + Tournament: local mirror of Wagers.sol / Tournament.sol ----
  //
  // The player is the only human, so bots stand in for every counterparty: a
  // challenge is auto-accepted by a named bot, and a bracket auto-fills with
  // bots. Bot races run on the REAL engine (no synthetic results) so replays
  // and stats stay honest.

  function fnv(str) {
    let h = 2166136261 >>> 0;
    for (let i = 0; i < str.length; i++) { h ^= str.charCodeAt(i); h = Math.imul(h, 16777619) >>> 0; }
    return h >>> 0;
  }
  /// A bot's brain is a real rival brain for the tier, slotted by name hash.
  function botBrainFor(name, tierIdx) {
    const roster = RIVALS[tierIdx] || RIVALS[0];
    return roster[fnv(name) % roster.length];
  }
  /// Resolve a bot address to the name we minted it under (for brain selection).
  function botNameOf(addr) {
    const b = S.arena.bots[addr];
    return b ? b.name : 'bot';
  }
  /// The brain a FIELDED car races with: the player's own brain for the player's
  /// address, otherwise the bot car's rival brain for this tier. Mirrors
  /// Wagers.settle racing `carA`/`carB` (the fielded brains), not the fielders.
  /// Which brain does a carId refer to? Callers pass it as a BigInt: the engine
  /// keys brains by pet tokenId, so refreshBrain / the scout drawer now pass a
  /// TOKEN id. Legacy bot-address ids (arena bots) are still resolved too.
  function brainForId(id) {
    if (id === undefined || id === null) return BRAIN;
    let v;
    try { v = BigInt(id); } catch (e) { return null; }
    if (v === BigInt(DEMO_ADDR)) return BRAIN;
    for (const a in S.arena.bots) {
      try { if (BigInt(a) === v) return carBrain(a, S.arena.bots[a].tierIdx); } catch (e) {}
    }
    // Token-keyed carId: the SELECTED pet, an archived owned pet, or a bot stud.
    const tb = tokenBrain(Number(v));
    if (tb) return tb;
    return null;
  }

  function carBrain(addr, tierIdx) {
    if (addr === DEMO_ADDR) return BRAIN;
    return botBrainFor(botNameOf(addr), tierIdx);
  }
  /// Race epsilon for a fielded car: player uses mood-derived eps, a bot car uses
  /// the tier's rival eps; weather is added to both (Wagers `raceEpsOf + weather`).
  function carEps(addr, tierIdx) {
    const w = weatherPct();
    const raw = addr === DEMO_ADDR ? (raceEpsPct() + w) : (TIER_CFG[tierIdx].rivalEps + w);
    return Math.min(25, raw);   // Wagers._cap clamps at 25
  }
  /// A car is scoutable iff it is the player (a real pet) and hasn't opted out, or
  /// a bot (bots are always scoutable). Mirrors PocketGP.scoutable.
  function scoutableOf(who) {
    if (who === DEMO_ADDR) return S.exists && !S.arena.scoutOptOut[DEMO_ADDR];
    if (S.arena.bots[who]) return true;
    return false;
  }
  /// Credit the player's BYTES for a won prize under the 70/30 fielder/owner
  /// split. The only human is the player, so: a bot fielder pays the player
  /// nothing; a self-fielded player win pays in full; a player fielding a bot's
  /// car keeps 70% and the bot's 30% simply vanishes from the player's view (but
  /// is still subtracted, so the arithmetic matches Wagers._payoutSplit).
  function payoutSplitBytes(fielderAddr, carAddr, amount) {
    if (fielderAddr !== DEMO_ADDR) return;          // bot fielder → player gets nothing
    if (carAddr === DEMO_ADDR) { S.bytes += amount; return; }   // self-fielded → full
    const ownerCut = Math.floor(amount * OWNER_SHARE_BPS / 10000);
    S.bytes += amount - ownerCut;                   // fielder (player) keeps 70% + dust
  }
  /// Mint the next bot (unique fake address + a tier roster name) and register it
  /// so a fielded bot car can later be resolved back to a brain.
  function newBot(tierIdx) {
    const i = S.arena.nextBot++;
    const names = TIER_BOTS[tierIdx] || TIER_BOTS[0];
    const addr = botAddr(i), name = names[i % names.length];
    S.arena.bots[addr] = { name, tierIdx };
    return { addr, name };
  }
  /// Run the 2-car race and record the result on the match. Uses the same
  /// engine/encodeRace machinery as the base game; tierTag 202 = PvP marker,
  /// and S.lastRace is stored so the UI replay works.
  function settleMatch(m, matchId) {
    const tier = m.tierIdx;
    // The FIELDED cars race (their brains), not necessarily the fielders.
    const idA = m.carA === DEMO_ADDR ? PLAYER_ID : 0xC0000 + matchId * 2;
    const idB = m.carB === DEMO_ADDR ? PLAYER_ID : 0xC0000 + matchId * 2 + 1;
    const ids = [idA, idB];
    const eps = new Map([[idA, carEps(m.carA, tier) / 100], [idB, carEps(m.carB, tier) / 100]]);
    const res = ENGINE.simulateRace(TRACKS[tier], [
      { id: idA, brain: carBrain(m.carA, tier) },
      { id: idB, brain: carBrain(m.carB, tier) },
    ], { training: false, raceEpsilons: eps, seed: rnd32() });
    const lr = encodeRace(res, 202, false, ids);
    S.lastRace = lr;
    // subject is entrant[0] = car A (Wagers runs runRace with carA in slot 0)
    m.winnerIdx = lr.subjectRank === 0 ? 0 : 1;
    m.status = 2;
    // PvP escrow: the winning side's pot (minus a never-minted rake) is split
    // 70/30 between the winning FIELDER and the winning CAR's owner.
    if (m.stake > 0) {
      const pot = m.stake * 2;
      const rake = Math.floor(pot * WAGER_RAKE_BPS / 10000);
      const fielderAddr = m.winnerIdx === 0 ? m.aAddr : m.bAddr;
      const carAddr = m.winnerIdx === 0 ? m.carA : m.carB;
      payoutSplitBytes(fielderAddr, carAddr, pot - rake);
    }
  }
  /// Lock an Open match by assigning a bot as side b (fielding its OWN car), and
  /// let the bot place a counter-bet on itself (~= the player stake) so the
  /// spectator pool is two-sided even before the player bets.
  function botAccept(m, stake) {
    const bot = newBot(m.tierIdx);
    m.bName = bot.name; m.bAddr = bot.addr; m.carB = bot.addr;   // bot self-fields
    m.status = 1;
    m.poolB += Math.max(MIN_BET, stake);
  }
  /// Schedule this round's pairings as bettable (status 1, stake 0) matches.
  /// Entrants are (fielder, car) pairs; the CARS race, the fielders ride along in
  /// pendA/pendB so the winning car maps back to its pair. An odd survivor gets a
  /// bye and is carried straight into nextAlive.
  function scheduleRound(c) {
    c.pending = []; c.pendA = []; c.pendB = []; c.nextAlive = [];
    const n = c.alive.length;
    let i = 0;
    for (; i + 1 < n; i += 2) {
      const eA = c.alive[i], eB = c.alive[i + 1];
      c.pending.push(openTourneyMatch(c, eA, eB));
      c.pendA.push(eA); c.pendB.push(eB);
    }
    if (i < n) c.nextAlive.push(c.alive[i]);   // bye
  }
  /// Open a bracket match. Mirrors Wagers.openExternal: the CARS are the parties
  /// (self-fielded from Wagers' view), so a/b == carA/carB and stake is 0; the
  /// Tournament does its own fielder/owner split on the champion payout.
  function openTourneyMatch(c, eA, eB) {
    const id = S.arena.matches.length;
    S.arena.matches.push({
      aName: c.names[eA.car] || 'bot', aAddr: eA.car, bName: c.names[eB.car] || 'bot', bAddr: eB.car,
      stake: 0, tierIdx: c.tierIdx, trackId: c.tierIdx, settleBlock: 0, status: 1,
      winnerIdx: 0, poolA: 0, poolB: 0, carA: eA.car, carB: eB.car,
    });
    return id;
  }
  /// mirrors PocketGP.dailyMultPct — same decaying schedule as the Ghost, on a
  /// separate per-day try counter.
  function dailyMultPct() {
    const tries = S.arena.dailyTries[dayIndex()] || 0;
    const dec = tries * GHOST_MULT_STEP_PCT;
    return dec + GHOST_MULT_FLOOR_PCT >= GHOST_MULT_START_PCT
      ? GHOST_MULT_FLOOR_PCT : GHOST_MULT_START_PCT - dec;
  }
  /// Open a challenge FIELDING `car` (Wagers.openChallengeFor). The player is the
  /// only human, so a named bot auto-accepts side B immediately (fielding its own
  /// car) — exactly as the plain openChallenge path does. Fielding a car that
  /// isn't the player's own requires the car's consent (scoutable).
  function openChallengeCore(tierIdx, stake, car) {
    if (!(stake > 0)) throw new Error('stake');
    if (car !== DEMO_ADDR && !scoutableOf(car)) throw new Error('not scoutable');
    if (S.bytes < stake) throw new Error('insufficient bytes');
    S.bytes -= stake;
    const m = {
      aName: 'you', aAddr: DEMO_ADDR, bName: null, bAddr: ZERO_ADDR,
      stake, tierIdx, trackId: tierIdx, settleBlock: 0, status: 0, winnerIdx: 0,
      poolA: 0, poolB: 0, carA: car, carB: ZERO_ADDR,
    };
    S.arena.matches.push(m);
    botAccept(m, stake);   // only human is you → a named bot accepts immediately
  }
  /// Register the player FIELDING `car` into the current bracket
  /// (Tournament.registerFor). One entry per fielder; a fielded bot car needs
  /// consent. Bots then auto-fill so a solo player can run a full bracket.
  function registerCore(car) {
    const c = S.arena.cup;
    if (!c || c.status !== 1) throw new Error('bad state');
    if (c.entrants.some(e => e.fielder === DEMO_ADDR)) throw new Error('already in');
    if (car !== DEMO_ADDR && !scoutableOf(car)) throw new Error('not scoutable');
    if (c.entryFee > 0) {
      if (S.bytes < c.entryFee) throw new Error('insufficient bytes');
      S.bytes -= c.entryFee;
    }
    c.pool += c.entryFee;
    c.entrants.push({ fielder: DEMO_ADDR, car });
    c.names[DEMO_ADDR] = 'you';
    if (car !== DEMO_ADDR) c.names[car] = c.names[car] || botNameOf(car);
    for (let k = 0; k < 3; k++) {            // auto-fill so a solo player can run
      const bot = newBot(c.tierIdx);
      c.entrants.push({ fielder: bot.addr, car: bot.addr });
      c.names[bot.addr] = bot.name;
      c.pool += c.entryFee;
    }
  }

  // --- ABI-shaped dispatch (returns already-decoded values, like rpc.js does) ---
  function call(to, selector, types, args, retTypes) {
    // campaign / community / IG / bracket / USDC surfaces (demo/net-campaign.js)
    if (typeof DEMO_EXT !== 'undefined') { const r = DEMO_EXT.call(to, selector, types, args, retTypes); if (r !== undefined) return r; }
    switch (selector) {
      case SEL.tierCount: return [TIER_CFG.length];
      case SEL.bytesBal:  return [S.bytes];
      case SEL.getPetCard: {
        // Rich card for one TOKEN (mirrors PetLens.getPetCard: old getPet minus
        // `balance`). Reading an OWNED token swaps it into the live S-slot, so
        // the client-side selection follows reads with no switching tx.
        const id = Number(args && args[0]);
        const none = { exists: false, name: '', paint: 0, paintsOwned: 0, fedTs: 0, satiation: 0,
          chainNow: nowSec(), streak: 0, upgrades: [0, 0, 0], trainRaces: 0,
          races: 0, wins: 0, moodLvl: 0, raceEpsPct: 0, trainEpsPct: 0 };
        if (!id) return none;
        if (isMyToken(id)) {
          if (id !== S.activeToken) swapActive(id);
          if (!S.exists) return none;
          return { exists: true, name: S.name, paint: S.paint, paintsOwned: S.paintsOwned,
            fedTs: S.fedTs, satiation: SATIATION[S.upgrades[0]], chainNow: nowSec(),
            streak: S.streak, upgrades: S.upgrades.slice(), trainRaces: S.trainRaces,
            races: S.races, wins: S.wins, moodLvl: moodLevel(), raceEpsPct: raceEpsPct(),
            trainEpsPct: trainEpsPct() };
        }
        const st = S.stable.studs[id];
        if (st) return { exists: true, name: st.name, paint: 0, paintsOwned: 1,
          fedTs: nowSec(), satiation: SATIATION[0], chainNow: nowSec(), streak: 0,
          upgrades: [0, 0, 0], trainRaces: 0, races: st.races, wins: st.wins,
          moodLvl: 3, raceEpsPct: 3, trainEpsPct: 90 };
        return none;
      }
      case SEL.getProgress: {
        const id = Number(args && args[0]);
        if (id && isMyToken(id) && id !== S.activeToken) swapActive(id);
        return [S.trophies.slice(), S.bestSteps.slice()];
      }
      case SEL.getTier: {
        const i = args[0], c = TIER_CFG[i];
        return [i, c.entry, c.purse.slice(), c.rivalEps,
                [0xA000 + i * 16, 0xA001 + i * 16, 0xA002 + i * 16]];
      }
      case SEL.getTrack: {
        if (args[0] >= 800 && args[0] < 900 && S.workshop[args[0] - 800]) {
          // creator content: serve the RAW tile bytes + TrackManager-exact BFS
          const ct = CHAIN.getTrack(wsChainTrack(args[0] - 800));
          return [ct.w, ct.h, ct.fastest, Uint8Array.from(ct.tiles), Uint8Array.from(ct.progress), Uint8Array.from(ct.starts)];
        }
        const t = args[0] >= 900 ? dailyTrack() : args[0] >= 800 ? wsTrack(args[0] - 800) : TRACKS[args[0]];
        const w = t.width, h = t.height;
        const tiles = new Uint8Array(w * h), prog = new Uint8Array(w * h);
        for (let y = 0; y < h; y++) for (let x = 0; x < w; x++) {
          const tile = t.layout[y][x], p = tile.p;
          let f = 0;
          if (p.wall) f |= 1;
          if (p.sticky) f |= 2;
          if (p.finish) f |= 4;
          if (p.start) f |= 8;
          tiles[y * w + x] = ((p.speed & 0xF) << 4) | f;
          prog[y * w + x] = Math.min(255, tile.progress);
        }
        const starts = new Uint8Array(t.startingTiles.flatMap(s => [s.x, s.y]));
        return [w, h, t.fastestTickTime, tiles, prog, starts];
      }
      case SEL.getLastRace: return lastRaceTuple();
      case SEL.wsCount:  // 0x06661abd — collides with Wagers.count(); route by `to`
        return [to === ADDR.wagers ? S.arena.matches.length : S.workshop.length];
      case SEL.wsCheck: {
        const w = args[0], h = args[1], tiles = toBytes(args[2]);
        try {
          ENGINE.chain.buildTrackBytes(w, h, tiles);   // solvability (TrackManager.addTrack, byte-exact)
          const { pct, cap } = aliasBytes(tiles, w, h);
          return [pct, pct <= cap];
        } catch (e) { return [100, false]; }
      }
      case SEL.wsPage: {
        const from = args[0], n = args[1];
        const slice = S.workshop.slice(from, from + n);
        return [
          // author as an address + trackId in the demo's workshop id range (800+idx,
          // what getTrack serves) so community-world registration can use them
          slice.map(e => (e.author === 'you' ? DEMO_ADDR : e.author)), slice.map((_, i) => 800 + from + i), slice.map(e => e.name),
          slice.map(e => e.attempts), slice.map(e => e.finishes), slice.map(e => e.racers.length),
          slice.map(e => e.bestSteps), slice.map(e => e.par), slice.map(e => e.aliasPct),
          slice.map(e => e.createdAt), slice.map(e => e.earned || 0),   // 11th: cumulative royalties
        ];
      }
      case SEL.today: return [dayIndex()];
      // ---- GhostPack views (the evolving boss) ----
      case SEL.moltReady: return [S.ghostPack.absorbedSinceMolt >= MOLT_CADENCE * PACK_SIZE];
      case SEL.championId:                                        // the member you fight
      case SEL.ghostOpponent: return [memberId(S.ghostPack.championIdx % PACK_SIZE)];
      case SEL.memberIds: return [[0, 1, 2, 3].map(memberId)];
      case SEL.packStats: {                                       // (ids, absorbed, finishes)
        const gp = S.ghostPack;
        return [[0, 1, 2, 3].map(memberId), gp.absorbedTotal.slice(), gp.lastEval.slice()];
      }
      case SEL.gpGeneration: return [S.ghostPack.generation];
      case SEL.gpAbsorbedSinceMolt: return [S.ghostPack.absorbedSinceMolt];
      // ghostCommits(player) — positional (stake, opponentId, targetBlock,
      // multPct, tierIdx, pending). No blocks in the demo: targetBlock 0 means
      // the UI's eth_blockNumber poll (guarded) falls through and settles now.
      case SEL.ghostCommits: {
        const c = S.ghostCommit;
        if (!c || !c.pending) return [0, 0, 0, 0, 0, false, 0];
        return [c.stake, c.opponentId, 0, c.multPct, c.tierIdx, true, c.petToken || 0];
      }
      case SEL.brainCommitted:   // per-PET ghost freeze flag
        return [!!(S.ghostCommit && S.ghostCommit.pending
                   && Number(S.ghostCommit.petToken || 0) === Number(args[0]))];
      case SEL.ghostRaces: return [S.ghostRaces];
      case SEL.ghostWins: return [S.ghostWins];
      case SEL.ghostLosses: return [S.ghostLosses];
      case SEL.dailyClaimed: return [!!S.dailyClaimed[dayIndex()]];
      case SEL.ghostFoughtToday: return [!!S.ghostPaid[dayIndex()]];
      case SEL.ghostMultPct: return [ghostMultPct()];
      case SEL.weatherPct: return [weatherPct()];
      case SEL.dailyTrackOf: { dailyTrack(); return [901 + (dayIndex() % 100)]; }
      case SEL.leaderboard: {
        const b = S.boards[args[0]] || [];
        return [b.map(e => e.who), b.map(e => e.steps)];
      }
      case SEL.getBrain: {
        const b = brainForId(args && args[0]) || ENGINE.newBrain();
        const hashes = [], packed = [];
        for (const [h, q] of b.entries()) {
          hashes.push(h);
          packed.push((((q[0] & 0xff) | ((q[1] & 0xff) << 8) | ((q[2] & 0xff) << 16) | ((q[3] & 0xff) << 24)) >>> 0));
        }
        return [hashes, packed];
      }
      // ---- NN brains (QRaceEngine.getNNBrain / brainKind / nnQRow) ----
      // Demo pets race on the legacy tabular twin, so every pet is kind 0 unless a
      // dev hook (_demo.nnBrain) switches its ENGINE.chain brain. Served from
      // CHAIN so the words + forward pass are the byte-exact on-chain ones.
      case SEL.getNNBrain: { const r = CHAIN.getNNBrain(BigInt(args[0])); return [r.kind, r.words]; }
      case SEL.brainKind: return [CHAIN.getNNBrain(BigInt(args[0])).kind];
      case SEL.nnQRow: return [CHAIN.nnQRow(BigInt(args[0]), Number(args[1]) >>> 0)];
      case SEL.brainStats: {
        const b = brainForId(args && args[0]);
        if (!b) return [0, 0, 0];
        const bp = ENGINE.brainProgress(b);
        return [bp.statesSeen, bp.avgConfidence, bp.wallStates];
      }
      // ---- Finish-reliability rating (any address) ----
      // ---- Scouting consent ----
      // ---- Wagers views ----
      case SEL.getMatch: {
        const m = S.arena.matches[args[0]];
        if (!m) return [ZERO_ADDR, ZERO_ADDR, 0, 0, 0, 0, 0, 0, 0];
        return [m.aAddr, m.bAddr, m.stake, m.tierIdx, m.settleBlock, m.status, m.winnerIdx, m.poolA, m.poolB];
      }
      case SEL.matchesGetter: {
        // Wagers.matches(id) auto-getter — positional struct, field order VERIFIED
        // against src/Wagers.sol: a, b, stake, tierIdx, trackId, settleBlock,
        // status, winnerIdx, carA, carB. The UI reads carA/carB at [8]/[9].
        const m = S.arena.matches[args[0]];
        if (!m) return [ZERO_ADDR, ZERO_ADDR, 0, 0, 0, 0, 0, 0, ZERO_ADDR, ZERO_ADDR];
        return [m.aAddr, m.bAddr, m.stake, m.tierIdx, m.trackId, m.settleBlock, m.status, m.winnerIdx, m.carA, m.carB];
      }
      case SEL.betOnA: { const b = S.arena.bets[args[0]]; return [b ? b.onA : 0]; }
      case SEL.betOnB: { const b = S.arena.bets[args[0]]; return [b ? b.onB : 0]; }
      case SEL.claimedBet: return [!!S.arena.claimed[args[0]]];
      // ---- Tournament views ----
      case SEL.cur: {
        const c = S.arena.cup;
        if (!c) return [0, 0, 0, 0, 0, 0, 0, ZERO_ADDR];
        return [c.status, c.tierIdx, c.tierIdx, c.entryFee, c.round, c.alive.length, c.pool, c.champion];
      }
      case SEL.entrantCount: return [S.arena.cup ? S.arena.cup.entrants.length : 0];
      // aliveList returns the surviving CARS (the racers); aliveFielders the
      // fielders behind them, in the same order.
      case SEL.aliveList: return [S.arena.cup ? S.arena.cup.alive.map(e => e.car) : []];
      case SEL.aliveFielders: return [S.arena.cup ? S.arena.cup.alive.map(e => e.fielder) : []];
      case SEL.pendingMatches: return [S.arena.cup ? S.arena.cup.pending.slice() : []];
      case SEL.tournamentId: return [S.arena.cupId || 0];
      case SEL.registered:   // keyed on the FIELDER (msg.sender)
        return [!!(S.arena.cup && S.arena.cup.entrants.some(e => e.fielder === DEMO_ADDR))];
      // ---- PocketGP daily wager ----
      case SEL.dailyMultPct: return [dailyMultPct()];
      // Pit-item inventory — tokenId-keyed (consumables are the PET's).
      case SEL.tonics: {
        const id = Number(args[0]);
        if (id === S.activeToken) return [S.tonics || 0];
        const pp = S.stable.pets[id]; return [pp ? (pp.tonics || 0) : 0];
      }
      case SEL.treads: {
        const id = Number(args[0]);
        if (id === S.activeToken) return [S.treads || 0];
        const pp = S.stable.pets[id]; return [pp ? (pp.treads || 0) : 0];
      }
      // ---- Stables / breeding (stage 4) ----
      case SEL.getPetByToken: return tokenPet(args[0]);   // app.js reads this object directly on the demo
      case SEL.healthOfToken: return [tokenHealth(args[0])];
      case SEL.scoutableToken: {
        const id = Number(args[0]);
        if (isMyToken(id)) return [S.exists && !S.arena.scoutOptOut[DEMO_ADDR]];
        return [true];   // studs are always scoutable
      }
      case SEL.raceEpsOfToken: return [Number(args[0]) === S.activeToken ? raceEpsPct() : 3];
      case SEL.ownerOfToken:
      case SEL.nftOwnerOf: return [tokenOwner(args[0])];
      case SEL.totalMinted: return [totalMinted()];
      case SEL.lineage: return tokenLineage(args[0]);
      case SEL.childCount: return [Number(S.stable.childCount[Number(args[0])] || 0)];
      case SEL.studListed: {
        const id = Number(args[0]);
        return [!!S.stable.studs[id] || !!S.stable.listed[id]];
      }
      case SEL.studFee: {
        const id = Number(args[0]);
        if (S.stable.studs[id]) return [S.stable.studs[id].feeBytes];
        return [S.stable.fee[id] || 0];
      }
      case SEL.retired: {
        const id = Number(args[0]);
        return [!!S.stable.studs[id] || !!S.stable.retired[id]];
      }
      case SEL.breedCdtFee: return [BigInt('2000000000000000000')];
      case SEL.petPrice: return [BigInt(PET_PRICE_USDC)];   // 3 USDC (practice), approve-then-hatch like chain
      case SEL.cdtAllowance: return [BigInt('0xffffffffffffffffffffffffffffffff')];  // boundless: approve is a no-op on the demo
      default: throw new Error('demo: unknown call selector ' + selector);
    }
  }

  // GhostRearmed(address indexed player, uint64 targetBlock) — same topic0 a
  // real node emits (cast keccak "GhostRearmed(address,uint64)"), so ui/app.js
  // decodes demo and live settle receipts with one code path.
  const GHOST_REARMED_TOPIC = '0x7b5b0a5aef9cf00d9127a76c6cac57f032ee7dfb203407339fb3b5b15d0d6137';
  function ghostRearmedReceipt(targetBlock) {
    const pad = (v) => BigInt(v).toString(16).padStart(64, '0');
    return {
      status: '0x1',
      logs: [{ address: ADDR.game, topics: [GHOST_REARMED_TOPIC, '0x' + pad(DEMO_ADDR)], data: '0x' + pad(targetBlock) }],
    };
  }

  function send(to, selector, types, args) {
    if (typeof DEMO_EXT !== 'undefined') {
      const r = DEMO_EXT.send(to, selector, types, args);
      if (r !== undefined) { save(); return r; }
    }
    switch (selector) {
      case SEL.createPet:
        // PocketGP.createPet: transferFrom(petPrice USDC) -> Treasury, first.
        if (typeof DEMO_EXT !== 'undefined') DEMO_EXT.pullUsdc(ADDR.game, PET_PRICE_USDC);
        if (!S || !S.exists) {
          // first hatch = a fresh game world
          S = freshSave(); BRAIN = ENGINE.newBrain();
          // hatching costs 3 USDC (charged above) — NO BYTES grant, no CDT
          S.exists = true; S.name = args[0]; S.fedTs = nowSec();
          normalizeStable();   // re-seed the studs + mint this hatchling a token id
        } else {
          // ADDITIONAL pet: archive the current one, hatch a fresh sibling.
          // Multi-pet is token-keyed — both stay playable with no switch tx.
          S.stable.pets[S.activeToken] = snapshotActive();
          const nid = ++S.stable.nextId;
          BRAIN = ENGINE.newBrain();
          S.exists = true; S.name = args[0]; S.paint = 0; S.paintsOwned = 1;
          S.fedTs = nowSec(); S.streak = 0; S.upgrades = [0, 0, 0];
          S.trainRaces = 0; S.races = 0; S.wins = 0; S.tonics = 0; S.treads = 0;
          S.recentFinishBits = 0; S.recentCount = 0;
          S.trophies = [0, 0, 0, 0, 0, 0, 0, 0]; S.bestSteps = [0, 0, 0, 0, 0, 0, 0, 0];
          S.seedBase = rnd32(); S.bred = false; S.lastRace = null; S.pursePaid = 0;
          S.activeToken = nid;
        }
        break;
      case SEL.rename: demandMyPet(args[0]); S.name = args[1]; break;
      case SEL.feed: {
        demandMyPet(args[0]);
        const cost = SNACK_PRICE[S.upgrades[0]];
        if (S.bytes < cost) throw new Error('insufficient bytes');
        S.bytes -= cost; S.fedTs = nowSec();
        break;
      }
      case SEL.buyUpgrade: {
        demandMyPet(args[0]);
        const kind = args[1], lvl = S.upgrades[kind];
        const table = kind === 0 ? SNACK_UPG_COST : kind === 1 ? FOCUS_COST : TUTOR_COST;
        if (lvl >= table.length) throw new Error('maxed');
        if (S.bytes < table[lvl]) throw new Error('insufficient bytes');
        S.bytes -= table[lvl]; S.upgrades[kind] = lvl + 1;
        break;
      }
      case SEL.buyPaint: {
        demandMyPet(args[0]);
        const idx = args[1];
        if (idx >= NUM_PAINTS) throw new Error('bad paint');
        if ((S.paintsOwned & (1 << idx)) === 0) {
          if (S.bytes < PAINT_PRICE) throw new Error('insufficient bytes');
          S.bytes -= PAINT_PRICE; S.paintsOwned |= (1 << idx);
        }
        S.paint = idx;
        break;
      }
      case SEL.clearHead:
        demandMyPet(args[0]);
        assertBrainNotCommitted();   // GhostPending(): THIS pet frozen while committed
        assertNotRetired();          // wiping a stud's brain would rug lineage buyers
        BRAIN = ENGINE.newBrain();
        S.trainRaces = 0;
        S.seedBase = (Math.random() * 4294967296) >>> 0;
        S.recentFinishBits = 0; S.recentCount = 0;   // a fresh start clears the record too
        break;
      // Commit phase (commit-reveal seeding): burn the stake, lock the payout
      // rate (the decay step is charged HERE — the burn IS the try), snapshot
      // the champion. NO race, NO payout in this dispatch. The demo has no
      // blocks, so targetBlock is 0 and settleGhost is available immediately.
      case SEL.challengeGhost: {
        demandMyPet(args[0]);          // the pet whose brain is committed
        const stake = args[2];
        if (!(stake > 0 && stake <= MAX_STAKE)) throw new Error('bad stake');
        if (S.ghostCommit && S.ghostCommit.pending) throw new Error('ghost challenge pending — settle it first');
        // Retired pets keep ghost access as a FUN exhibition: no stake at risk,
        // no payout at settle (a wager needs a payout path). Brain stays frozen.
        const retired = isActiveRetired();
        if (!retired && S.bytes < stake) throw new Error('insufficient bytes');
        const mult = ghostMultPct();                       // read BEFORE the try counter bumps
        S.ghostTries[dayIndex()] = (S.ghostTries[dayIndex()] || 0) + 1;
        if (!retired) S.bytes -= stake;                    // burned at commit; at risk every attempt (not for retirees)
        S.ghostCommit = {
          stake, multPct: mult, tierIdx: args[1], retired,
          opponentId: memberId(S.ghostPack.championIdx % PACK_SIZE),   // champion snapshotted at commit
          petToken: Number(S.activeToken),                 // per-PET freeze + settle races THIS pet
          pending: true,
        };
        break;
      }
      // Reveal phase: race the SNAPSHOTTED opponent, pay at the COMMITTED rate,
      // consume the commit. Permissionless on-chain; the demo has one player.
      case SEL.settleGhost: {
        const c = S.ghostCommit;
        if (!c || !c.pending) throw new Error('no ghost commit');
        // Aged-out seed. The demo has no real blocks, so expiry is injected
        // (RPC._demo.expireGhostSeed()); the branch mirrors PocketGP.settleGhost
        // — commit stays pending on a NEW targetBlock — INCLUDING the
        // GhostRearmed receipt log a real node would carry, so ui/app.js runs
        // the identical decode path in demo and live modes.
        if (c.seedExpired) {
          c.seedExpired = false;
          c.targetBlock = (c.targetBlock || 0) + GHOST_SETTLE_DELAY;
          save();
          return ghostRearmedReceipt(c.targetBlock);
        }
        // the COMMITTED pet races — even if the client played another pet since
        if (c.petToken && Number(c.petToken) !== Number(S.activeToken)) swapActive(Number(c.petToken));
        const d = dayIndex();
        const res = headToHead(TRACKS[c.tierIdx] || TRACKS[0], c.tierIdx, c.tierIdx, c.opponentId);
        const won = res.rankings[0] === PLAYER_ID;
        S.ghostCommit = null;
        if (won) {
          S.ghostWins++;
          // Retired pets earn zero and don't consume the once-a-day payout slot.
          if (!c.retired && !S.ghostPaid[d]) { S.ghostPaid[d] = true; S.bytes += Math.floor(c.stake * c.multPct / 100); }
        } else S.ghostLosses++;
        break;
      }
      case SEL.runDaily: {
        demandMyPet(args[0]);
        const retired = isActiveRetired();
        const d = dayIndex();
        const res = headToHead(dailyTrack(), 200, 200);
        const me = res.cars.find(c => c.id === PLAYER_ID);
        recordFinish(me.finished);   // daily run counts toward the finish record
        // Retired pets run for fun but earn ZERO and don't consume the daily slot.
        if (me.finished && !retired && !S.dailyClaimed[d]) {
          S.dailyClaimed[d] = true;
          S.bytes += (res.rankings[0] === PLAYER_ID ? DAILY_REWARD * 2 : DAILY_REWARD);
        }
        break;
      }
      case SEL.trainBatch: {
        demandMyPet(args[0]);
        const tier = args[1], count = args[2];
        const rot = [];
        for (let i = 0; i <= tier; i++) if (tierUnlocked(i)) rot.push(i);
        for (let k = 0; k < count; k++) doTrain(rot[k % rot.length]);
        break;
      }
      case SEL.wsPublish: {
        const w = args[0], h = args[1], tiles = toBytes(args[2]), name = toName(args[3]);
        const d = dayIndex();
        S.wsPublishedToday[d] = (S.wsPublishedToday[d] || 0);
        if (S.wsPublishedToday[d] >= 5) throw new Error('daily publish limit');
        let track;
        try { track = ENGINE.chain.buildTrackBytes(w, h, tiles); }   // TrackManager.addTrack gates
        catch (e) { throw new Error('unsolvable: ' + e.message); }
        const { pct: a, cap } = aliasBytes(tiles, w, h);
        if (a > cap) throw new Error('too aliased (' + a + '% > ' + cap + '%)');
        S.wsPublishedToday[d]++;
        S.workshop.push({
          author: 'you', name, tiles: Array.from(tiles), w, h,
          attempts: 0, finishes: 0, racers: [], bestSteps: 0,
          aliasPct: a, par: track.fastest, createdAt: nowSec(), earned: 0,
        });
        break;
      }
      case SEL.wsRace: {
        const idx = args[0];
        demandMyPet(args[1]);   // race(idx, petId, seed)
        const e = S.workshop[idx];
        if (!e) throw new Error('no such track');
        // Track royalty: the racer burns RACE_FEE, the author is minted
        // AUTHOR_SHARE (net supply -1 = a sink). The author is always 'you' in
        // the demo, so racing your own track nets -1 (burn 2, receive 1 back).
        if (S.bytes < RACE_FEE) throw new Error('insufficient bytes');
        S.bytes -= RACE_FEE;
        if (e.author === 'you') S.bytes += AUTHOR_SHARE;
        e.earned = (e.earned || 0) + AUTHOR_SHARE;
        const res = wsChainRace(idx);
        const me = res.cars.find(c => c.id === PLAYER_ID);
        e.attempts++;
        if (!e.racers.includes('you')) e.racers.push('you');
        if (me.finished) {
          e.finishes++;
          if (e.bestSteps === 0 || me.steps < e.bestSteps) e.bestSteps = me.steps;
        }
        break;
      }
      // -------------------------------------------------- scouting consent
      case SEL.setScoutable:   // store the INVERSE, so default (no call) = scoutable
        demandMyPet(args[0]);
        S.arena.scoutOptOut[DEMO_ADDR] = !args[1];
        break;
      // ------------------------------------------------------------ Wagers
      case SEL.openChallengeFor: {         // field pet TOKEN args[2]
        // The demo's arena keys cars by address; the player's own tokens map to
        // DEMO_ADDR (swapActive makes that token the live brain). Bot cars have
        // no tokens in the demo — fielding them is an on-chain-only flow now.
        demandMyPet(args[2]);
        if (healthOf(DEMO_ADDR) !== 3) throw new Error('not race-ready');   // NotRaceReady()
        openChallengeCore(args[0], args[1], DEMO_ADDR);
        break;
      }
      case SEL.acceptFor: {                // player accepts an Open match fielding pet TOKEN args[1]
        const m = S.arena.matches[args[0]];
        if (!m) throw new Error('no match');
        if (m.status !== 0) throw new Error('bad state');
        if (m.aName === 'you') throw new Error('self');   // can't accept your own
        demandMyPet(args[1]);
        if (healthOf(DEMO_ADDR) !== 3) throw new Error('not race-ready');   // NotRaceReady()
        if (S.bytes < m.stake) throw new Error('insufficient bytes');
        S.bytes -= m.stake;
        m.bName = 'you'; m.bAddr = DEMO_ADDR; m.carB = DEMO_ADDR; m.status = 1;
        break;
      }
      case SEL.cancelWager: {
        const m = S.arena.matches[args[0]];
        if (!m) throw new Error('no match');
        if (m.status !== 0) throw new Error('bad state');
        if (m.aName !== 'you') throw new Error('not a party');
        m.status = 3;               // Void
        S.bytes += m.stake;         // refund escrow
        break;
      }
      case SEL.bet: {
        const id = args[0], onA = args[1], amount = args[2];
        const m = S.arena.matches[id];
        if (!m || m.status !== 1) throw new Error('bad state');
        if (!(amount >= MIN_BET)) throw new Error('min');
        if (S.bytes < amount) throw new Error('insufficient bytes');
        S.bytes -= amount;
        const b = S.arena.bets[id] || (S.arena.bets[id] = { onA: 0, onB: 0 });
        if (onA) { b.onA += amount; m.poolA += amount; }
        else { b.onB += amount; m.poolB += amount; }
        break;
      }
      case SEL.settle: {
        const id = args[0];
        const m = S.arena.matches[id];
        if (!m || m.status !== 1) throw new Error('bad state');
        settleMatch(m, id);
        break;
      }
      case SEL.claim: {
        const id = args[0];
        const m = S.arena.matches[id];
        if (!m) throw new Error('no match');
        if (!(m.status === 2 || m.status === 3)) throw new Error('unsettled');
        if (S.arena.claimed[id]) throw new Error('claimed');
        // NB: unlike a reverting tx, a thrown demo call does NOT roll back state,
        // so every guard must run BEFORE we mark the match claimed.
        const b = S.arena.bets[id] || { onA: 0, onB: 0 };
        if (m.status === 3) {                 // Void: refund own bets, no rake
          const mine = b.onA + b.onB;
          if (!(mine > 0)) throw new Error('nothing');
          S.arena.claimed[id] = true;
          S.bytes += mine;
          break;
        }
        const wonA = m.winnerIdx === 0;
        const mineWin = wonA ? b.onA : b.onB;
        if (!(mineWin > 0)) throw new Error('nothing');
        const winPool = wonA ? m.poolA : m.poolB;
        const losePool = wonA ? m.poolB : m.poolA;
        const rake = Math.floor(losePool * WAGER_RAKE_BPS / 10000);
        S.arena.claimed[id] = true;
        S.bytes += mineWin + Math.floor((losePool - rake) * mineWin / winPool);
        break;
      }
      // -------------------------------------------------------- Tournament
      case SEL.cupCreate: {
        const c = S.arena.cup;
        if (c && (c.status === 1 || c.status === 2)) throw new Error('bad state');
        S.arena.cupId = (S.arena.cupId || 0) + 1;
        S.arena.cup = {
          status: 1, tierIdx: args[0], entryFee: args[1], round: 0, pool: 0,
          champion: ZERO_ADDR, championCar: ZERO_ADDR,
          // entrants / alive / nextAlive hold (fielder, car) pairs; pendA/pendB
          // carry the two entries of each pending match so a winning car maps back.
          entrants: [], names: {}, alive: [], nextAlive: [], pending: [], pendA: [], pendB: [],
        };
        break;
      }
      case SEL.registerForToken:            // enter fielding pet TOKEN args[0]
        demandMyPet(args[0]);
        if (healthOf(DEMO_ADDR) !== 3) throw new Error('not race-ready');   // NotRaceReady()
        registerCore(DEMO_ADDR);
        break;
      case SEL.cupStart: {
        const c = S.arena.cup;
        if (!c || c.status !== 1) throw new Error('bad state');
        if (c.entrants.length < 2) throw new Error('not enough');
        c.status = 2; c.round = 1;
        c.alive = c.entrants.slice();
        scheduleRound(c);
        break;
      }
      case SEL.advanceRound: {
        const c = S.arena.cup;
        if (!c || c.status !== 2) throw new Error('bad state');
        for (let k = 0; k < c.pending.length; k++) {
          const m = S.arena.matches[c.pending[k]];
          if (!m || m.status !== 2) throw new Error('settle all matches first');
          // winnerOf returns the winning CAR; carry its (fielder, car) pair on
          const winCar = m.winnerIdx === 0 ? m.carA : m.carB;
          c.nextAlive.push(winCar === c.pendA[k].car ? c.pendA[k] : c.pendB[k]);
        }
        c.alive = c.nextAlive.slice();
        if (c.alive.length === 1) {
          c.status = 3;
          c.champion = c.alive[0].fielder;
          c.championCar = c.alive[0].car;
          const prize = c.pool - Math.floor(c.pool * CUP_RAKE_BPS / 10000);
          if (prize > 0) payoutSplitBytes(c.alive[0].fielder, c.alive[0].car, prize);
          break;
        }
        c.round++;
        scheduleRound(c);
        break;
      }
      // ---------------------------------------------------- PocketGP daily
      case SEL.runDailyWagered: {
        demandMyPet(args[0]);
        assertNotRetired();   // wagered daily barred for retirees (no payout path)
        const stake = args[1];
        if (!(stake > 0 && stake <= MAX_STAKE)) throw new Error('bad stake');
        const d = dayIndex();
        const mult = dailyMultPct();                 // read BEFORE the try counter bumps
        S.arena.dailyTries[d] = (S.arena.dailyTries[d] || 0) + 1;
        if (S.bytes < stake) throw new Error('insufficient bytes');
        S.bytes -= stake;
        const res = headToHead(dailyTrack(), 200, 200);
        const me = res.cars.find(c => c.id === PLAYER_ID);
        recordFinish(me.finished);   // daily run counts toward the finish record
        if (me.finished) {
          if (!S.dailyClaimed[d]) {                   // flat daily reward, once/day
            S.dailyClaimed[d] = true;
            S.bytes += (res.rankings[0] === PLAYER_ID ? DAILY_REWARD * 2 : DAILY_REWARD);
          }
          S.bytes += Math.floor(stake * mult / 100);   // wager payout on top
        }
        break;
      }
      // ------------------------------------------------------ GhostPack molt
      case SEL.molt: moltPack(args[0]); break;   // permissionless once moltReady()
      // ------------------------------------------------------ pit items
      // Burn BYTES (PocketGP token.burn) and stash the item. Buying is allowed in
      // any weather — a Tread bought on a calm day is simply saved for later.
      case SEL.buyTonic: {
        demandMyPet(args[0]);
        const n = Number(args[1]);
        if (S.bytes < TONIC_PRICE * n) throw new Error('insufficient bytes');
        S.bytes -= TONIC_PRICE * n; S.tonics += n;
        break;
      }
      case SEL.buyTread: {
        demandMyPet(args[0]);
        const n = Number(args[1]);
        if (S.bytes < TREAD_PRICE * n) throw new Error('insufficient bytes');
        S.bytes -= TREAD_PRICE * n; S.treads += n;
        break;
      }
      case SEL.train: demandMyPet(args[0]); doTrain(args[1]); return { status: '0x1' };
      case SEL.race:  demandMyPet(args[0]); doRace(args[1]);  return { status: '0x1' };
      // Ladder race that spends items — mirrors PocketGP.raceWithItems. Only the
      // ladder path has this hook; ghost/daily/wager never pass item flags.
      case SEL.raceWithItems: demandMyPet(args[0]); doRace(args[1], !!args[3], !!args[4]); return { status: '0x1' };
      // ---- Stables / breeding ----
      case SEL.cdtApprove: break;   // no-op on the demo (cdtAllowance is boundless)
      // (setActivePet is GONE — selection is client-side; swapActive stays as
      // the internal token-dispatch mechanism.)
      case SEL.listStud: {
        const id = Number(args[0]);
        if (!isMyToken(id)) throw new Error('not your pet');
        S.stable.listed[id] = true; S.stable.fee[id] = Number(args[1]) || 0;
        break;
      }
      case SEL.delistStud: {
        const id = Number(args[0]);
        S.stable.listed[id] = false; delete S.stable.fee[id];
        break;
      }
      case SEL.breed: {
        const stud = Number(args[0]), dam = Number(args[1]);
        if (stud === dam) throw new Error('same token');
        if (!isMyToken(dam)) throw new Error('not your dam');
        const studBrain = tokenBrain(stud), damBrain = tokenBrain(dam);
        if (!studBrain || !damBrain) throw new Error('missing parent');
        // Breeding.breed: the foal takes the parents' brain KIND (audit fix
        // 2026-10-03); mixed kinds revert KindMismatch before any fee.
        const kind = CHAIN.getNNBrain(BigInt(stud)).kind;
        if (kind !== CHAIN.getNNBrain(BigInt(dam)).kind) throw new Error('KindMismatch');
        // stud fee (BYTES) — only when the stud is someone else's (bot) pet
        if (!isMyToken(stud)) {
          const fee = S.stable.studs[stud] ? S.stable.studs[stud].feeBytes : (S.stable.fee[stud] || 0);
          if (S.bytes < fee) throw new Error('insufficient bytes');
          S.bytes -= fee;   // paid to the stud's owner — leaves your wallet
        }
        // flat anti-spam fee: 2 USDC transferFrom -> Treasury (Breeding.BREED_FEE)
        if (typeof DEMO_EXT !== 'undefined') DEMO_EXT.pullUsdc(ADDR.breeding, BREED_FEE_USDC);
        const gStud = S.stable.studs[stud] ? 0 : ((S.stable.lineage[stud] && S.stable.lineage[stud].generation) || 0);
        const gDam = (S.stable.lineage[dam] && S.stable.lineage[dam].generation) || 0;
        const childGen = Math.max(gStud, gDam) + 1;
        // retire both parents from RACING (first breed only; breeding stays open)
        S.stable.retired[stud] = true; S.stable.retired[dam] = true;
        // progeny badge counters (both parents) — mirrors Breeding.childCount
        S.stable.childCount[stud] = (S.stable.childCount[stud] || 0) + 1;
        S.stable.childCount[dam] = (S.stable.childCount[dam] || 0) + 1;
        // archive the dam as a retired owned pet; the foal takes over the live
        // S-slot (the client selects the newest token — pure client choice now)
        if (dam !== S.activeToken) swapActive(dam);
        const damSnap = snapshotActive(); damSnap.retired = true;
        S.stable.pets[dam] = damSnap;
        if (S.stable.pets[stud]) S.stable.pets[stud].retired = true;   // self-stud: your stud retires too
        const childId = ++S.stable.nextId;
        const childSeed = rnd32();
        const childBrain = kind !== 0 ? ENGINE.newBrain() : ENGINE.breedBrains(studBrain, damBrain, childSeed, MUTATE_PCT, 40);
        resetToBredChild(childId, childBrain, stud, dam, childGen);
        S.graduated = false;   // only Genesis starters are born graduated (PocketGP.initBredPet)
        if (kind !== 0) {
          // NN foal on the chain core: setBrainKind(foal, kind, seed) +
          // breedBrains(stud, dam, foal, seed, 15, 40) — Breeding.breed's op
          CHAIN.setBrainKind(BigInt(childId), kind, childSeed >>> 0);
          CHAIN.breedBrains(BigInt(stud), BigInt(dam), BigInt(childId), childSeed >>> 0, MUTATE_PCT, 40);
          if (typeof DEMO_EXT !== 'undefined') DEMO_EXT._.persistBrain(childId);
        }
        break;
      }
      default: throw new Error('demo: unknown send selector ' + selector);
    }
    save();
    return { status: '0x1' };
  }

  // Minimal JSON-RPC shim so the shared parlor code (ui/app.js) can enumerate
  // studs via eth_getLogs on the demo exactly as it does on chain. Synthesizes a
  // StudListed log for every currently-listed stud (bot + player-listed).
  const STUD_LISTED_TOPIC = '0x091a341c318fde8d329cc1912817f3011aed7b7395c6b3253514b322b822987c';
  // Bred(child, stud, dam, generation, studFeePaid): topics[1..3] = child/stud/dam.
  const BRED_TOPIC = '0x1d39e96174146c9fdae7bf16d5f218ec28e21c96490b720d88d0a26252e34877';
  // RaceReplay(player, ticks, numCars, pbp, rps, modeFlags, ripenTicks) — the
  // demo log carries every field PRE-DECODED (ticks/numCars/pbp/rps/modeFlags/
  // ripenTicks, no ABI data hex); app.js takes that branch when RPC.decode is
  // absent, same convention as the stud logs. Both the current topic
  // (keccak "RaceReplay(address,uint16,uint8,bytes,bytes,uint8,uint8)") and the
  // pre-2026-09-27 5-field topic are answered, so the demo keeps working whichever
  // constant the UI carries.
  const RACE_REPLAY_TOPIC = ENGINE.chain.topic(ENGINE.chain.RACE_REPLAY_SIG);
  const RACE_REPLAY_TOPIC_V1 = '0xea4d1c3ab79df1d4a24087b4dbd141dfb3e8ff944e9abc3115bf08d597d24a91';
  async function rpc(method, params) {
    if (typeof DEMO_EXT !== 'undefined') { const r = DEMO_EXT.rpc(method, params); if (r !== undefined) return r; }
    if (method === 'eth_getLogs') {
      const topic = (n) => '0x' + BigInt(n).toString(16).padStart(64, '0');
      const want = (params && params[0] && params[0].topics && params[0].topics[0]) || STUD_LISTED_TOPIC;
      if (want === RACE_REPLAY_TOPIC || want === RACE_REPLAY_TOPIC_V1) {
        const lr = S.lastRace;
        if (!lr) return [];
        return [{ topics: [want, topic(BigInt(DEMO_ADDR))],
                  ticks: lr.ticks, numCars: lr.numCars,
                  pbp: Array.from(lr.pbp), rps: Array.from(lr.rps),
                  // older saves predate the tail: a legacy race arms no mode
                  modeFlags: lr.modeFlags | 0,
                  ripenTicks: lr.ripenTicks === undefined ? ENGINE.chain.constants.DEFAULT_RIPEN_TICKS : lr.ripenTicks }];
      }
      if (want === BRED_TOPIC) {
        // Synthesize a Bred log per lineage entry (player-bred children AND the
        // seeded bot foals) so the parlor's progeny scan works on the demo.
        const out = [];
        for (const k in S.stable.lineage) {
          const l = S.stable.lineage[k];
          out.push({ topics: [BRED_TOPIC, topic(k), topic(l.stud || 0), topic(l.dam || 0)], data: '0x' });
        }
        return out;
      }
      const listed = new Set();
      for (const k in S.stable.studs) listed.add(Number(k));
      for (const k in S.stable.listed) if (S.stable.listed[k]) listed.add(Number(k));
      return [...listed].map(id => ({ topics: [STUD_LISTED_TOPIC, topic(id)], data: '0x' }));
    }
    return null;
  }

  async function init() {
    load();
    for (let i = 0; i < TIER_CFG.length; i++) {
      const c = TIER_CFG[i];
      const grid = ENGINE.generateMaze(c.cols, c.rows, c.seed, { braid: c.braid, goo: c.goo, boost: c.boost });
      TRACKS.push(ENGINE.buildTrack(grid, c.key, i));
      RIVALS.push(RIVAL_BRAINS[i].map(ENGINE.deserializeBrain));
    }
    if (typeof DEMO_EXT !== 'undefined') DEMO_EXT.init(BRIDGE);
    return { addr: ADDR, from: DEMO_ADDR };
  }

  // Hatch a fresh token into the stable exactly like createPet's paths (first
  // pet = fresh world, else archive the active pet) — used by the Genesis mirror.
  function hatchToken(name, opts = {}) {
    if (!S || !S.exists) {
      S = freshSave(); BRAIN = ENGINE.newBrain();
      S.exists = true; S.name = name; S.fedTs = nowSec();
      normalizeStable();
    } else {
      S.stable.pets[S.activeToken] = snapshotActive();
      const nid = ++S.stable.nextId;
      BRAIN = ENGINE.newBrain();
      S.exists = true; S.name = name; S.paint = 0; S.paintsOwned = 1;
      S.fedTs = nowSec(); S.streak = 0; S.upgrades = [0, 0, 0];
      S.trainRaces = 0; S.races = 0; S.wins = 0; S.tonics = 0; S.treads = 0;
      S.recentFinishBits = 0; S.recentCount = 0;
      S.trophies = [0, 0, 0, 0, 0, 0, 0, 0]; S.bestSteps = [0, 0, 0, 0, 0, 0, 0, 0];
      S.seedBase = rnd32(); S.lastRace = null; S.pursePaid = 0;
      S.activeToken = nid;
    }
    S.bred = !!opts.bred; S.graduated = !!opts.graduated;
    save();
    return S.activeToken;
  }
  // Internal bridge for demo/net-campaign.js (NOT part of the RPC surface the UI
  // uses — the UI only ever sees init/call/send/rpc/from/addr).
  const BRIDGE = {
    get S() { return S; }, CHAIN, DEMO_ADDR, ADDR, nowSec, dayIndex, save, rnd32,
    isMyToken: (id) => isMyToken(id), tokenBrain: (id) => tokenBrain(id), tokenHealth: (id) => tokenHealth(id),
    tokenName: (id) => { const p = tokenPet(id); return (p && p.name) || ''; },
    hatchToken, activeToken: () => S.activeToken,
    workshop: () => S.workshop, wsChainTrack: (idx) => wsChainTrack(idx),
    setLastRaceFromChain(res) { S.lastRace = encodeChainRace(res); save(); },
    get bytes() { return S.bytes; }, set bytes(v) { S.bytes = v; },
    get cdt() { return S.cdt; }, set cdt(v) { S.cdt = v; },
    ownedTokens() { const out = []; if (S.exists && S.activeToken) out.push(S.activeToken); for (const k in S.stable.pets) out.push(Number(k)); return out.sort((a, b) => a - b); },
  };
  return {
    init, call, send, rpc, _bridge: BRIDGE,
    // dev helper (mirrors ui/rpc.js sendFrom): a local "bot" account sends —
    // only the bracket surface honors it (demo/net-campaign.js)
    sendFrom(from, to, selector, types, args) {
      const r = DEMO_EXT.sendFrom(from, to, selector, types, args);
      if (r === undefined) throw new Error('demo: sendFrom unsupported for ' + selector);
      save(); return r;
    },
    get from() { return DEMO_ADDR; },
    get addr() { return ADDR; },
    // demo-only controls
    _demo: {
      warp(sec) { demoWarp += sec; save(); },
      reset() {
        try { localStorage.removeItem(SAVE_KEY); } catch (e) {}
        if (typeof DEMO_EXT !== 'undefined') DEMO_EXT.wipe();
        location.reload();
      },
      grant(n) { S.bytes += n; save(); },
      trainMany(tierIdx, n) { for (let i = 0; i < n; i++) doTrain(tierIdx); },
      // "Watch a race first" (onboarding §3): a spectator race between two shipped
      // rival brains on the real engine — no player entrant, no state mutated. It
      // just parks the play-by-play in S.lastRace for chGetLastRace/playReplay to
      // pick up, exactly like doRace/headToHead do.
      exhibition(tierIdx = 0) {
        const roster = RIVALS[tierIdx] || RIVALS[0];
        const ids = [0xE000 + tierIdx * 16, 0xE001 + tierIdx * 16];
        const entrants = [{ id: ids[0], brain: roster[0] }, { id: ids[1], brain: roster[1 % roster.length] }];
        const eps = new Map([[ids[0], 0.06], [ids[1], 0.06]]);
        const res = ENGINE.simulateRace(TRACKS[tierIdx], entrants, { training: false, raceEpsilons: eps, seed: rnd32() });
        S.lastRace = encodeRace(res, tierIdx, false, ids);   // in-memory only; never persisted
        return true;
      },
      // Mark the pending ghost commit's seed as aged-out so the NEXT settle
      // re-arms (with its GhostRearmed receipt log) instead of racing — the
      // only way to exercise the re-arm UX on a backend with no blocks.
      // Dev hook: give the ACTIVE pet an NN brain view (kind 1-4) on ENGINE.chain
      // so the NN policy heatmap can be exercised without a chain. View-only:
      // demo tier/training races still run the legacy tabular twin.
      nnBrain(kind = 2, seed = 0xB0D) {
        const id = BigInt(S.activeToken || PLAYER_ID);
        CHAIN.setBrainKind(id, kind, seed >>> 0);
        return CHAIN.getNNBrain(id).kind;
      },
      // Dev hook: load an NN brain (kind + weight words) onto any chain car id
      // — e.g. a campaign bud, to exercise the probe-gated curriculum UI.
      setNNBrain(id, kind, words) {
        CHAIN.setBrainKind(BigInt(id), kind, 1);
        CHAIN.setNNBrainWeights(BigInt(id), words.map(BigInt));
        return CHAIN.getNNBrain(BigInt(id)).kind;
      },
      expireGhostSeed() {
        if (S.ghostCommit && S.ghostCommit.pending) { S.ghostCommit.seedExpired = true; save(); }
      },
    },
  };
})();
