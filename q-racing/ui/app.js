'use strict';
/* ============================================================================
   MAZE RUNNERS: POCKET GP — on-chain Tamagotchi racer UI.
   All game state lives in the PocketGP/QRaceEngine contracts on anvil; this
   file only reads state, sends txs, and animates the play-by-play bytes the
   engine records for every race. Hands off the wheel.

   REPLAY RENDERER SCOPE (2026-09-06): this file renders the full P2/P3/L2 tile
   set — CRATE 0xF0 (smash + splinters), HURDLE 0xE0 (jump arcs), and now the L2
   classes: PLOT 0xD0 (4-state harvest machine), CARRY item 0x90 / deposit 0xA0
   (pickup/deliver), RAM shoves (impact FX from the displaced-position stream), and
   the reserved future classes 0x50..0xC0 (subtle placeholder tints). All L2 draws
   are keyed on the new tile bytes / reconstructed events and no-op on legacy
   replays (crate-alive-style overlays start empty; carrying[] all-false), so every
   pre-L2 replay renders byte-identical.
   TECH DEBT: the demo JS twin `demo/engine.js` is STILL P2/P3/L2-free — its own
   SCOPE NOTE documents the P2/P3 gap; L2 (plot/carry/ram/reserved) is likewise NOT
   ported there. That stays safe only because the demo generates its own maze bytes
   and never emits 0xD0/0x90/0xA0/0x50..0xC0; do NOT hand engine.js a track with any
   L2 byte without porting QRaceEngine.sol's plot/carry/ram semantics first.
   ========================================================================== */

// ------------------------------------------------------------ chain surface
const SEL = {
  // ---- PocketGP gameplay — every write is now TOKEN-KEYED (pet tokenId = arg0) ----
  createPet: 'd3816bac', rename: '3ec2d836', feed: 'f59dfdfb',
  buyUpgrade: '40356c01', buyPaint: '97a2a291', train: '10b0d81e', race: '772f51ec',
  getProgress: 'e11efa06', getTier: 'ca636054',
  tierCount: '96b55f7d', bytesBal: '90dc4870',
  getLastRace: 'fe9d2621', getBrain: '87693e38', brainStats: 'f13d059e',
  // QRaceEngine NN brain read path (policy heatmap): getNNBrain(uint256) returns
  // (uint8 kind, uint256[] words); nnQRow(uint256,uint32) is the on-chain probe
  // the JS forward pass below mirrors (kept for tooling/parity checks).
  getNNBrain: 'a0f413f6', brainKind: 'acbcc6f0', nnQRow: 'ac4a9611',
  getTrack: '629058ca', clearHead: 'd16a9d67', trainBatch: '060ec31f',
  wsPublish: '0ec4e242', wsRace: '41281b12', wsPage: 'ebb9e69c', wsCheck: 'c6068b6b',
  wsCount: '06661abd', getRpsBrain: '8c852da8',
  leaderboard: '06daa8ca', challengeGhost: 'b3fb308d', runDaily: '673f47cc',
  today: 'b74e452b', ghostWins: '3c1d37c3', ghostLosses: 'e1d976f0',
  ghostRaces: '8e180266', dailyClaimed: '38d384bd', ghostFoughtToday: 'cae05fc9', ghostMultPct: 'aa5f1a0b',
  dailyTrackOf: 'a1111c10',
  // ---- Arena: Wagers (RPC.addr.wagers) — token-native openChallengeFor/acceptFor ----
  wOpenFor: 'b3b17591', wCancel: '40e58ee5', wAcceptFor: '1b663e5e', wBet: '8decaec0',
  wSettle: '8df82800', wClaim: '379607f5', wCount: '06661abd', wGetMatch: '3d092b3d',
  wBetOnA: '78f1f1ca', wBetOnB: '627692c4', wClaimed: '120aa877',
  wMatches: '4768d4ef',                                            // matches(uint256) auto-getter
  // ---- Arena: Tournament (RPC.addr.tournament) — token-native registerForToken ----
  tCreate: '4ab2d84d', tRegisterForToken: '81b56993', tStart: 'be9a6555', tAdvance: '1ba9998b',
  tCur: '4fe24251', tEntrantCount: '89f3beb6', tAliveList: '04ce0b69', tPending: '926626e2',
  tTournamentId: 'f809ab43', tRegistered: 'b2dd5c07', tAliveFielders: '4faa2929',
  // ---- Arena: PocketGP wagered daily + weather ----
  runDailyWagered: '9fda8f6b', dailyMultPct: '6292b650', weatherPct: 'feae3985',
  // ---- Scouting + fielding (field another pet's tokenId for a 70/30 split) ----
  setScoutable: '8d010852',                                        // PocketGP setScoutable(id,bool)
  // ---- GhostPack: the evolving endgame boss (RPC.addr.ghostPack) ----
  gpMoltReady: '45cc16f2', gpMolt: '0f184001', gpChampionId: 'ae838961',
  gpPackStats: '9291ab8e', gpMemberIds: '2c42a466',
  gpGeneration: '17219522', gpAbsorbedSinceMolt: 'bf6fcda6',      // auto-getters
  ghostOpponent: '54ef83dd',                                       // PocketGP → pack champion
  // ---- Commit-reveal Ghost seeding (PocketGP challengeGhost/settleGhost) ----
  // settleGhost stays per-WALLET (races the tokenId snapshotted at commit);
  // brainCommitted(tokenId) is the per-PET freeze flag.
  settleGhost: '5eeb6e62', ghostCommits: '755848d2', brainCommitted: 'f9138dfb',
  // ---- Consumables: pit items (PocketGP buyTonic/buyTread/raceWithItems) ----
  // DESIGN LAW: an item modifies the RACE, never the BRAIN, and applies ONLY to
  // the ladder-tier race path (raceWithItems). Ghost/daily/wager/workshop races
  // pass no item hook on purpose — a deliberate no-pay-to-win boundary.
  buyTonic: '5f14fe94', buyTread: '8e58d32b', raceWithItems: 'c0a9e262',
  tonics: 'a287ba93', treads: 'de923faf',                          // tokenId-keyed mappings
  // ---- Stables: token-keyed pet surface (stage 4) ----
  // PocketGP: token-native raw pet record.
  getPetByToken: '48768ea1', healthOfToken: '6a283b09',
  recentFinishBits: 'f5063259', recentCount: '6c3a0276',   // now TOKEN-keyed public mappings
  // PetLens (RPC.addr.petLens): scoutable/eps/owner/card moved here for EIP-170 headroom.
  scoutableToken: '670ba247', raceEpsOfToken: 'f52e3e06',
  ownerOfToken: 'c57ac5d6', unlockProgress: 'b40477c9', getPetCard: '68212829',
  // Bytes token (RPC.addr.token): balanceOf(address) — the wallet's BYTES balance.
  tokenBal: '70a08231',
  // PetNFT (RPC.addr.petNFT): the ERC-721 that keys the stable.
  nftOwnerOf: '6352211e', nftBalanceOf: '70a08231', totalMinted: 'a2309ff8',
  // Breeding (RPC.addr.breeding): stud market + retire-to-breed lineage.
  listStud: '7be60762', delistStud: 'b3ac4ff9', breed: 'd9ecad7b',
  breedCdtFee: '0f2f1250', lineage: 'b1ccfb66', retired: '9152a319',
  studListed: '358fcde9', studFee: '441daca8', childCount: '5540d526',
  // CDT (RPC.addr.cdt): anti-spam fee approvals for hatch + breed.
  cdtApprove: '095ea7b3', cdtAllowance: 'dd62ed3e', cdtBalanceOf: '70a08231',
  petPrice: 'bd42115f',
  // ---- USDC fee flows (owner ruling 2026-09-27: every fee is USDC, 6 dec,
  // straight transferFrom to the q-racing Treasury). ERC-20 selectors are the
  // standard ones; mint(address,uint256) is MockUSDC's permissionless dev faucet
  // (anvil only — a real USDC has no such function).
  usdcBalanceOf: '70a08231', usdcAllowance: 'dd62ed3e', usdcApprove: '095ea7b3', usdcMint: '40c10f19',
  breedFee: '1037c469',                                   // Breeding.BREED_FEE() = 2e6
  budFee: '82138247',                                     // WorldCampaign.BUD_FEE() = 1e6
  // Genesis (RPC.addr.genesis): the three certified starter lines, 3 USDC each.
  genMintStarter: 'cef3368d', genStarterLines: 'a9db850e', genLinesSet: '1b0dc83b', genMintFee: 'd7bf81a3',
  // Treasury (RPC.addr.treasury): the Monday pot (weekly yield split by the
  // Monday daily finishers; entry per bud carId per week, pull-claim).
  trUnassigned: '73afce6e', trReserved: 'fe60d12c', trWeekOf: 'b5c29887', trWeekInfo: '5e205ed5',
  trEntryOf: 'ad9c5b83', trClaimed: 'a4c88260', trClaim: 'ea8dc2fd', trMondayEnd: '231a75a1',
  trIsMonday: '4224e801', trSink: 'c74e820e', trCloseWeek: '61a7e1ca',
};
// MondayEntry(uint32 indexed week, uint256 indexed carId, address indexed payee)
const MONDAY_ENTRY_TOPIC = '0x5397e3379a7242a977bf6cce931acb17c183254bc5a5dc2d34dd70248cd04000';
const GAME = () => RPC.addr.game;
const ENGINE_A = () => RPC.addr.engine;
const TM = () => RPC.addr.trackManager;
const WORKSHOP = () => RPC.addr.workshop || RPC.addr.game;
const WAGERS = () => RPC.addr.wagers;
const TOURNEY = () => RPC.addr.tournament;
const PACK = () => RPC.addr.ghostPack;   // GhostPack, absent on pre-pack deployments
const PETLENS = () => RPC.addr.petLens;  // scoutable/eps/owner reads (EIP-170 spill-over)
const NFT = () => RPC.addr.petNFT;       // the ERC-721 keying the stable
const BREEDING = () => RPC.addr.breeding;// stud market + lineage
const CDT = () => RPC.addr.cdt;          // anti-spam fee token (hatch + breed)
const TOKEN = () => RPC.addr.token;      // the Bytes ERC-20 (wallet BYTES balance)
const USDC = () => RPC.addr.usdc;        // fee token (hatch 3 · starter 3 · bud 1 · breed 2 USDC)
const GENESIS = () => RPC.addr.genesis;  // starter-line hatchery
const TREASURY = () => RPC.addr.treasury;// USDC fees land here; weekly Monday pot
// MIN_BET / stake amounts are plain whole BYTES, exactly like challengeGhost —
// no wei/1e18 scaling anywhere in this game. encUint BigInts them on the way out.
const MIN_BET = 1;

/// The rich pet card for one tokenId. PetLens.getPetCard returns (Card memory) —
/// a single struct return wrapped behind a leading tuple-offset word (same shape
/// as getPetByToken), so on chain we strip that word and hand the inner data to
/// RPC.decode; the demo backend returns the object directly. Card == the old
/// getPet tuple MINUS the `balance` field (BYTES now lives on the Bytes token).
async function chGetPetCard(id) {
  const raw = await RPC.call(PETLENS(), SEL.getPetCard, ['uint256'], [id]);
  if (!RPC.decode) return raw;   // demo backend already returns a decoded object
  const hex = raw.startsWith('0x') ? raw.slice(2) : raw;
  const inner = '0x' + hex.slice(64);   // drop the tuple-offset word
  const r = RPC.decode(
    ['bool', 'string', 'uint8', 'uint16', 'uint64', 'uint64', 'uint64', 'uint16', 'uint8[3]', 'uint32', 'uint32', 'uint32', 'uint8', 'uint8', 'uint8'],
    inner);
  return {
    exists: r[0], name: r[1], paint: r[2], paintsOwned: r[3], fedTs: r[4], satiation: r[5],
    chainNow: r[6], streak: r[7], upgrades: r[8], trainRaces: r[9],
    races: r[10], wins: r[11], moodLvl: r[12], raceEpsPct: r[13], trainEpsPct: r[14],
  };
}
/// Wallet BYTES balance. On chain it is the Bytes ERC-20 balanceOf(you) at
/// RPC.addr.token (wired at deploy); the demo serves it via SEL.bytesBal. Fall
/// back to bytesBal if the token address isn't wired yet.
async function chBytesBal() {
  const t = TOKEN();
  if (t) {
    try { const [b] = await RPC.call(t, SEL.tokenBal, ['address'], [RPC.from], ['uint256big']); return Number(b); }
    catch (e) { /* not wired — fall through to the demo/legacy path */ }
  }
  try { const [b] = await RPC.call(GAME(), SEL.bytesBal, ['address'], [RPC.from], ['uint']); return b; }
  catch (e) { return 0; }
}
async function chGetProgress(id) {
  const r = await RPC.call(GAME(), SEL.getProgress, ['uint256'], [id], ['uint16[8]', 'uint16[8]']);
  return { trophies: r[0], bestSteps: r[1] };
}
async function chGetTier(i) {
  const r = await RPC.call(GAME(), SEL.getTier, ['uint8'], [i], ['uint', 'uint', 'uint32[4]', 'uint', 'uint256[3]']);
  return { trackId: r[0], entry: r[1], purse: r[2], rivalEpsPct: r[3], rivalIds: r[4] };
}
async function chGetTrack(id) {
  const r = await RPC.call(TM(), SEL.getTrack, ['uint256'], [id], ['uint', 'uint', 'uint', 'bytes', 'bytes', 'bytes']);
  const [w, h, fastest, tiles, progress, starts] = r;
  const grid = [];
  for (let y = 0; y < h; y++) {
    const row = [];
    for (let x = 0; x < w; x++) {
      const b = tiles[y * w + x];
      // P2/P3: CRATE (0xF0) and HURDLE (0xE0) are EXACT-BYTE tiles (TrackManager.sol
      // / QRaceEngine.sol) — every flag bit clear, distinguished only by the high
      // nibble (0xF vs 0xE). They must be matched before the generic bit-flag decode
      // below, else they'd fall through as super-fast (speed 14/15) boost pads.
      const crate = b === 0xF0, hurdle = b === 0xE0;
      // L2 (TileTable.sol): the CONTACT/CARRY/reserved class bytes, all low-nibble
      // zero so every flag bit is clear, all authored nowhere in legacy tracks (so
      // every existing replay stays byte-exact). Like crate/hurdle they must be
      // matched here or the generic `b >> 4` speed decode would read their high
      // nibble as a boost pad (PLOT 0xD0 -> 13×, DEPOSIT 0xA0 -> 10×, ITEM 0x90 ->
      // 9×, …). TileTable.speed() road-clamps all of them to 1; mirror that.
      //   PLOT 0xD0 — CONTACT harvest class (4-state machine, reconstructed below)
      //   PICKUP_ITEM 0x90 / BELT 0xA0 — CARRY item + deposit tiles
      //   reservedClass 0x50..0xC0 (low nibble 0) — launch-enabled-but-inert
      //     future creator classes; render as a subtle tint, not invisible black.
      const plot = b === 0xD0;
      const item = b === 0x90, deposit = b === 0xA0;                     // CARRY tiles
      const reserved = (b & 0x0F) === 0 && b >= 0x50 && b <= 0xC0;       // TileTable.reservedClass (incl. item/deposit range)
      row.push({ wall: !!(b & 1), sticky: !!(b & 2), finish: !!(b & 4), start: !!(b & 8),
                 speed: (crate || hurdle || plot || reserved) ? 1 : Math.max(1, b >> 4),
                 progress: progress[y * w + x],
                 crate, hurdle, plot, item, deposit, reserved, rbyte: b });
    }
    grid.push(row);
  }
  return { w, h, fastest, grid };
}
// keccak256("RaceReplay(address,uint16,uint8,bytes,bytes,uint8,uint8)") — verified
// with cast (2026-09-27: + modeFlags [bit0 carry, bit1 ram, bit2 draft] and the
// effective ripenTicks; the old 5-field topic 0xea4d1c3a... is retired).
const RACE_REPLAY_TOPIC = '0x0dd803f4fd9ef31a6d189e284121a67cc427482d077f9475f74604cfbd8680bd';

/// Replay bytes moved out of storage (2026-09-01): getLastRace carries only a
/// keccak commitment (replayHash); the tick-by-tick pbp/rps arrive per race via
/// the RaceReplay event. Fetch the player's latest event; the demo backend
/// synthesizes the same log shape with the bytes already decoded (no RPC.decode
/// there, same convention as chStudInfo).
async function chGetReplayBytes(player) {
  const none = { pbp: new Uint8Array(0), rps: new Uint8Array(0), modeFlags: 0, ripenTicks: DEFAULT_RIPEN_TICKS };
  let logs;
  try {
    logs = await RPC.rpc('eth_getLogs', [{ address: ENGINE_A(), fromBlock: '0x0', toBlock: 'latest',
      topics: [RACE_REPLAY_TOPIC, '0x' + player.slice(2).toLowerCase().padStart(64, '0')] }]);
  } catch (e) { return none; }
  if (!logs || !logs.length) return none;
  const last = logs[logs.length - 1];
  // modeFlags/ripenTicks: the event's render-mode tail. Demo logs carry them
  // pre-decoded (absent on an older demo backend -> legacy 0 / engine default).
  if (!RPC.decode) return { pbp: Uint8Array.from(last.pbp), rps: Uint8Array.from(last.rps),
    modeFlags: Number(last.modeFlags || 0), ripenTicks: Number(last.ripenTicks || DEFAULT_RIPEN_TICKS) };
  const d = RPC.decode(['uint', 'uint', 'bytes', 'bytes', 'uint', 'uint'], last.data);
  return { pbp: d[2], rps: d[3], modeFlags: Number(d[4]), ripenTicks: Number(d[5]) || DEFAULT_RIPEN_TICKS };
}
async function chGetLastRace(who) {
  const player = who || RPC.from;
  const r = await RPC.call(ENGINE_A(), SEL.getLastRace, ['address'], [player],
    ['uint', 'bool', 'uint', 'uint', 'uint', 'uint256big', 'bytes', 'uint16[]', 'bytes']);
  const { pbp, rps, modeFlags, ripenTicks } = await chGetReplayBytes(player);
  return { tierTag: r[0], training: r[1], ticks: r[2], numCars: r[3], subjectRank: r[4],
           replayHash: r[5], pbp, rps, modeFlags, ripenTicks, rankIdx: r[6], steps: r[7], finishedFlags: r[8] };
}
async function chGetBrain() {
  const carId = BigInt(SELECTED || 0);   // brains are keyed by pet tokenId
  const r = await RPC.call(ENGINE_A(), SEL.getBrain, ['uint256'], [carId], ['uint32[]', 'uint32[]']);
  const brain = new Map();
  for (let i = 0; i < r[0].length; i++) {
    const p = r[1][i];
    const sb = (b) => (b > 127 ? b - 256 : b);
    brain.set(r[0][i], [sb(p & 0xff), sb((p >> 8) & 0xff), sb((p >> 16) & 0xff), sb((p >>> 24) & 0xff)]);
  }
  return brain;
}

/// NN brain for the selected pet: getNNBrain(carId) -> (uint8 kind, uint256[] words).
/// Returns null for a tabular pet (kind 0). Words are decoded as BigInt (the
/// flat RPC decoder Number()s uint arrays, which would shred packed lanes).
async function chGetNNBrain() {
  if (!SELECTED) return null;
  const raw = await RPC.call(ENGINE_A(), SEL.getNNBrain, ['uint256'], [BigInt(SELECTED)]);
  let kind, words;
  if (!RPC.decode) { [kind, words] = raw; }            // demo backend: already decoded
  else {
    const hex = raw.startsWith('0x') ? raw.slice(2) : raw;
    const word = (i) => BigInt('0x' + (hex.slice(i * 64, i * 64 + 64) || '0'));
    kind = word(0);
    const off = Number(word(1)) / 32, len = Number(word(off));
    words = [];
    for (let k = 0; k < len; k++) words.push(word(off + 1 + k));
  }
  kind = Number(kind);
  const L = NN_LAYOUT[kind];
  if (!L || !words || words.length !== L.nWords) return null;
  return { kind, m: nnLoadModel(words, kind), cache: new Map() };
}

async function chGhostInfo() {
  const [races] = await RPC.call(GAME(), SEL.ghostRaces, [], [], ['uint']);
  const [wins] = await RPC.call(GAME(), SEL.ghostWins, ['address'], [RPC.from], ['uint']);
  const [losses] = await RPC.call(GAME(), SEL.ghostLosses, ['address'], [RPC.from], ['uint']);
  const [day] = await RPC.call(GAME(), SEL.today, [], [], ['uint']);
  const [fought] = await RPC.call(GAME(), SEL.ghostFoughtToday, ['uint32', 'address'], [day, RPC.from], ['bool']);
  try { [GHOST_MULT] = await RPC.call(GAME(), SEL.ghostMultPct, ['address'], [RPC.from], ['uint']); } catch (e) { GHOST_MULT = 180; }
  const [claimed] = await RPC.call(GAME(), SEL.dailyClaimed, ['uint32', 'address'], [day, RPC.from], ['bool']);
  return { races, wins, losses, day, fought, claimed };
}
// Commit-reveal Ghost seeding: challengeGhost only COMMITS (burns stake, locks
// multPct, fixes targetBlock = commit + 4); settleGhost(player) is permissionless
// once block.number > targetBlock and races on blockhash(targetBlock). Read the
// player's live commit; null on old backends without the view.
async function chGhostCommit() {
  try {
    const r = await RPC.call(GAME(), SEL.ghostCommits, ['address'], [RPC.from],
      ['uint', 'uint', 'uint', 'uint', 'uint', 'bool', 'uint']);
    return { stake: r[0], opponentId: r[1], targetBlock: r[2], multPct: r[3], tierIdx: r[4], pending: r[5], playerId: r[6] || 0 };
  } catch (e) { return null; }
}

// The Ghost is an evolving PACK of 4 brains (GhostPack.sol). packStats() gives a
// per-member snapshot; championId() is the member you actually fight; moltReady()
// flips true once the pack has absorbed a full cadence per member (permissionless
// molt then re-breeds the weakest slot). Returns null on a pre-pack deployment
// (or the plain demo without a pack), so callers fall back to the legacy record.
async function chPackInfo() {
  const pack = PACK();
  if (!pack) return null;
  try {
    const [ids, absorbed, finishes] =
      await RPC.call(pack, SEL.gpPackStats, [], [], ['uint256[]', 'uint256[]', 'uint256[]']);
    if (!ids || !ids.length) return null;
    const [champId] = await RPC.call(pack, SEL.gpChampionId, [], [], ['uint']);
    const [ready] = await RPC.call(pack, SEL.gpMoltReady, [], [], ['bool']);
    let generation = 0, sinceMolt = 0;
    try { [generation] = await RPC.call(pack, SEL.gpGeneration, [], [], ['uint']); } catch (e) {}
    try { [sinceMolt] = await RPC.call(pack, SEL.gpAbsorbedSinceMolt, [], [], ['uint']); } catch (e) {}
    const championSlot = Math.max(0, ids.findIndex(x => Number(x) === Number(champId)));
    const total = absorbed.reduce((a, b) => a + Number(b), 0);
    return { ids, absorbed, finishes, champId, championSlot, ready, generation, sinceMolt, total };
  } catch (e) { return null; }
}

// Brains are public, so "scouting" is just reading a car's on-chain brain.
// The engine keys brains by the pet's tokenId (carId == tokenId), so a scouted
// car's stats are read by its token id.
async function chBrainStats(carId) {
  const r = await RPC.call(ENGINE_A(), SEL.brainStats, ['uint256'], [carId], ['uint', 'uint', 'uint']);
  return { statesSeen: r[0], avgConfidence: r[1], wallStates: r[2] };
}
// A pet's name for one tokenId (getPetByToken decodes exists+name off the front).
async function chPetNameOfToken(id) {
  try { const p = await chPetByToken(id); return p && p.exists !== false && p.name ? p.name : null; }
  catch (e) { return null; }
}
async function chLeaderboard(tier) {
  // demo returns names; the chain returns addresses
  const r = await RPC.call(GAME(), SEL.leaderboard, ['uint8'], [tier], ['address[]', 'uint16[]']);
  return r[0].map((who, i) => ({ who, steps: r[1][i] }));
}

// pure helpers mirroring the engine (display only; chain is authoritative)
const DIRS = [[0, -1], [0, 1], [-1, 0], [1, 0]];
// P3 (QRaceEngine.sol leftOf/rightOf): the car-frame perpendiculars of a
// heading, indexed U D L R — used only by the replay's best-effort cone-fire
// reconstruction (coneTargetJS below).
const CONE_LEFT = [2, 3, 1, 0];
const CONE_RIGHT = [3, 2, 0, 1];
// L2 RAM shove discriminator: is a (dx,dy) displacement a forward step along
// `heading`? A legally-moving car ALWAYS steps along its facing (moves/strafes set
// heading to the move dir; jumps advance along it), so a nonzero displacement that
// is NOT along-heading can only have come from an external shove. Purely cardinal
// deltas (the grid has no diagonals), so a same-axis, same-sign test suffices.
function alongHeading(dx, dy, heading) {
  const d = DIRS[heading] || [0, 0];
  const okX = d[0] === 0 ? dx === 0 : (dx !== 0 && Math.sign(dx) === d[0]);
  const okY = d[1] === 0 ? dy === 0 : (dy !== 0 && Math.sign(dy) === d[1]);
  return okX && okY;
}
// L2 step 4 RESERVED tile-class palette (TileTable.sol BOULDER/CONDUCTIVE/BURNING/
// FLAMMABLE/DIGGABLE/HAZARD — bytes 0x50/0x60/0x70/0x80/0xB0/0xC0). PICKUP_ITEM
// (0x90) and BELT (0xA0) share the reserved range but render as CARRY item/deposit,
// so they are intentionally absent here. Each is a launch-enabled class whose engine
// behavior is not built yet; the tint just keeps authored future content legible.
const RESERVED_TINT = {
  0x50: { c: '#8a93a8', label: '◆', name: 'Boulder',    blurb: 'pushable rock' },      // BOULDER — stone grey
  0x60: { c: '#59d5ff', label: '⌁', name: 'Conductive', blurb: 'carries a charge' },   // CONDUCTIVE — electric cyan
  0x70: { c: '#ff8a3a', label: '≈', name: 'Burning',    blurb: 'live flames' },        // BURNING — ember orange
  0x80: { c: '#ff5a5a', label: '△', name: 'Flammable',  blurb: 'catches fire' },       // FLAMMABLE — red
  0xB0: { c: '#b98a4d', label: '⛏', name: 'Diggable',   blurb: 'soft ground' },        // DIGGABLE — dirt brown
  0xC0: { c: '#ffd23a', label: '⚠', name: 'Hazard',     blurb: 'danger zone' },        // HAZARD — warning yellow
};
/// Runbook L2 step 4 item 4: reserved classes read as "coming soon" tiles. They
/// are registration-enabled (a creator may author them today) but their engine
/// behavior rows are unbuilt, so TileTable inert-degrades them to plain road.
const RESERVED_SOON_NOTE = 'Coming soon: this tile class is reserved for a future rule. Today it plays as plain road: normal speed, not a wall, no special effect.';
function reservedTip(b) {
  const rt = RESERVED_TINT[b];
  return rt ? `${rt.label} ${rt.name} (${rt.blurb}) · ${RESERVED_SOON_NOTE}` : '';
}
function stateHashJS(track, x, y, speed) {
  let key = 0;
  for (let i = 0; i < 4; i++) {
    const tx = x + DIRS[i][0] * speed, ty = y + DIRS[i][1] * speed;
    let flag = 4;
    if (tx < 0 || ty < 0 || ty >= track.h || tx >= track.w) flag = 0;
    else {
      const p = track.grid[ty][tx];
      flag = p.wall ? 0 : p.sticky ? 1 : (p.speed > 3) ? 2 : p.finish ? 3 : 4;
    }
    key |= flag << (i * 4);
  }
  return key >>> 0;
}
/// The engine's REAL speed-1 observation (QRaceEngine.stateHash): crate/hurdle
/// observe as wall (0), sticky 1, boost (TileTable.speed >= 3) 2, finish 3,
/// paint (raw speed nibble 0) 6, else road 4. The display stateHashJS above
/// reads boosts as `> 3` and has no paint flag (kept as-is: it feeds the IQ
/// coverage metric), so the 🧠 overlay keys brain rows through this instead.
/// Needs the raw tile byte (`rbyte`, set by chGetTrack); falls back otherwise.
function obsHashJS(track, x, y) {
  let key = 0;
  for (let i = 0; i < 4; i++) {
    const tx = x + DIRS[i][0], ty = y + DIRS[i][1];
    let flag;
    if (tx < 0 || ty < 0 || ty >= track.h || tx >= track.w) flag = 0;
    else {
      const p = track.grid[ty][tx];
      if (p.rbyte === undefined) return stateHashJS(track, x, y, 1);
      flag = (p.crate || p.hurdle || p.wall) ? 0 : p.sticky ? 1 : p.speed >= 3 ? 2
        : p.finish ? 3 : (p.rbyte >> 4) === 0 ? 6 : 4;
    }
    key |= flag << (i * 4);
  }
  return key >>> 0;
}
function brainSummary(brain) {
  let confSum = 0, wallStates = 0;
  for (const [hash, q] of brain.entries()) {
    let best = 0;
    for (let k = 1; k < 4; k++) if (q[k] > q[best]) best = k;
    confSum += Math.max(0, Math.min(100, q[best] * 100 / 127));
    if (((hash >>> (best * 4)) & 0xF) === 0) wallStates++;
  }
  const n = brain.size;
  return { statesSeen: n, mappedPct: Math.min(100, Math.round(n * 100 / 625)), avgConfidence: n ? Math.round(confSum / n) : 0, wallStates };
}

// ------------------------------------------------------------ NN brain viewer
// QBrainLib forward-pass MIRROR (src/QBrainLib.sol; byte-exact twin lives in
// demo/engine.js ENGINE.chain.nn, verified by test/demo-parity.js). The chain
// exposes getNNBrain(carId) -> (kind, packed words) as the policy-heatmap read
// path; the client unpacks once and runs the forward pass per cell instead of
// one nnQRow eth_call per tile. Integer semantics match Solidity: int8/int16
// two's-complement lanes, `>>` on int256 = arithmetic (floor) shift, `/` on
// int = truncation toward zero. Values stay < 2^53 so Number math is exact.
// This is the REPRESENTATION view (activeFromHash, no in-race ext features),
// exactly what nnQRow / nnQRow9 / nnQRow10 return.
const NN_LAYOUT = {
  1: { nParams: 292,  nWords: 10, lanes: 32, out: 4 },
  2: { nParams: 1236, nWords: 78, lanes: 16, out: 4,  b1: 1152, w2: 1168, b2: 1232 },
  3: { nParams: 1321, nWords: 83, lanes: 16, out: 9,  b1: 1152, w2: 1168, b2: 1312 },
  4: { nParams: 1338, nWords: 84, lanes: 16, out: 10, b1: 1152, w2: 1168, b2: 1328 },
};
const NN_OFF_LB = 288, NN_HID = 16;
function nnLoadModel(words, kind) {
  const L = NN_LAYOUT[kind];
  const bits = 256 / L.lanes, m = new Array(L.nParams);
  let p = 0;
  for (let i = 0; i < L.nWords && p < L.nParams; i++) {
    let w = BigInt(words[i]);
    for (let k = 0; k < L.lanes && p < L.nParams; k++) { m[p++] = Number(BigInt.asIntN(bits, w)); w >>= BigInt(bits); }
  }
  return m;
}
/// Raw (unquantized) Q vector for one observation hash — QBrainLib.forwardLinear
/// (kind 1) / forwardMLP / forwardMLP9 / forwardMLP10 (kinds 2-4).
function nnForward(m, kind, hash) {
  // QBrainLib.activeFromHash: route flag 7 (work ahead) -> Normal col + work
  // col 59 + d*4; hash bit 16 (carry holding) -> col 57.
  const active = [];
  for (let d = 0; d < 4; d++) {
    const f = (hash >>> (d * 4)) & 0xF;
    if (f === 7) active.push(d * 7 + 4, 59 + d * 4); else active.push(d * 7 + f);
  }
  if (hash & 0x10000) active.push(57);
  if (kind === 1) {
    const q = [m[NN_OFF_LB], m[NN_OFF_LB + 1], m[NN_OFF_LB + 2], m[NN_OFF_LB + 3]];
    for (const c of active) for (let a = 0; a < 4; a++) q[a] += m[c * 4 + a];
    return q;
  }
  const L = NN_LAYOUT[kind], h = new Array(NN_HID);
  for (let j = 0; j < NN_HID; j++) h[j] = m[L.b1 + j];
  for (const c of active) for (let j = 0; j < NN_HID; j++) h[j] += m[c * NN_HID + j];
  for (let j = 0; j < NN_HID; j++) if (h[j] < 0) h[j] = Math.trunc(h[j] / 8);   // leaky ReLU, int div
  const q = new Array(L.out);
  for (let a = 0; a < L.out; a++) {
    let acc = 0;
    for (let j = 0; j < NN_HID; j++) acc += m[L.w2 + j * L.out + a] * h[j];
    q[a] = Math.floor(acc / 32768) + m[L.b2 + a];                                // int256 >> 15
  }
  return q;
}
/// QBrainLib.toQRow*: adaptive relative int8 quantization over the legal cols.
function nnToQRow(qu, legal) {
  let mx = -Infinity, mn = Infinity;
  for (let a = 0; a < qu.length; a++) if (legal & (1 << a)) { if (qu[a] > mx) mx = qu[a]; if (qu[a] < mn) mn = qu[a]; }
  const span = mx - mn, step = span > 255 ? Math.floor((span + 254) / 255) : 1;
  return qu.map((v, a) => (legal & (1 << a)) ? 127 - Math.min(255, Math.floor((mx - v) / step)) : -128);
}
/// Per-hash policy cell: quantized row (what nnQRow* returns), movement argmax,
/// raw max-Q over the 4 movement columns (heatmap value) and, for kinds 3/4,
/// the overall best action when it is a verb (strafe-fire 4-7 / JUMP 8 / DODGE 9).
function nnCell(nn, hash) {
  let c = nn.cache.get(hash);
  if (c) return c;
  const qu = nnForward(nn.m, nn.kind, hash);
  const q = nnToQRow(qu, nn.kind <= 2 ? 0xF : nn.kind === 3 ? 0x1FF : 0x3FF);
  let best = 0, all = 0;
  for (let k = 1; k < 4; k++) if (q[k] > q[best]) best = k;
  for (let k = 1; k < q.length; k++) if (q[k] > q[all]) all = k;
  let second = -Infinity;
  for (let k = 0; k < 4; k++) if (k !== best && q[k] > second) second = q[k];
  c = { q, best, verb: all >= 4 ? all : -1, value: Math.max(qu[0], qu[1], qu[2], qu[3]), margin: q[best] - second };
  nn.cache.set(hash, c);
  return c;
}

// ------------------------------------------------------------ client content
const TIER_META = [
  { icon: '🌱', name: 'Rookie Cup', blurb: 'Sleepy backlot circuit. Everyone bonks.',
    rivals: [{ name: 'Putt-Putt', color: '#8d99ae' }, { name: 'Sundae', color: '#f4a261' }, { name: 'Beep', color: '#90be6d' }] },
  { icon: '🛣️', name: 'Street Sprint', blurb: 'Night streets, sticky corners.',
    rivals: [{ name: 'Vanta', color: '#5f6c8f' }, { name: 'Mochi', color: '#f9a8d4' }, { name: 'Diesel', color: '#c97b4a' }] },
  { icon: '🏁', name: 'Pro Circuit', blurb: 'Real racers. Real racing lines.',
    rivals: [{ name: 'Karburetor', color: '#e63946' }, { name: 'Nyoom', color: '#59d5ff' }, { name: 'Tempest', color: '#94a3b8' }] },
  { icon: '💎', name: 'Elite GP', blurb: 'Big purses, bigger brains.',
    rivals: [{ name: 'Mirage', color: '#e9d8a6' }, { name: 'Volt', color: '#ffe66d' }, { name: 'Cascade', color: '#80ffdb' }] },
  { icon: '👑', name: 'Legend Labyrinth', blurb: 'The Minotaur lives here. Allegedly.',
    rivals: [{ name: 'The Minotaur', color: '#a83244' }, { name: 'Ariadne', color: '#c4b5fd' }, { name: 'Axle Rose', color: '#fb7185' }] },
];
const PAINTS = ['#4ef0b2', '#ffc94d', '#ff6b7a', '#59d5ff', '#b48bff', '#f97fd4', '#f8fafc', '#ff9f1c'];
const PAINT_PRICE = 25;
const SNACK_PRICE = [10, 15, 25], SNACK_UPG_COST = [80, 250], SATIATION_MIN = [25, 60, 150];
const FOCUS_COST = [70, 200, 500], TUTOR_COST = [100, 300, 700], ALPHAS = ['0.10', '0.13', '0.16', '0.20'];
// Consumables (pit items). Prices are on-chain CONSTANTS (PocketGP.TONIC_PRICE /
// TREAD_PRICE) — hardcoded here to save two RPC round-trips per render; if you
// change them in PocketGP.sol change them here too.
const TONIC_PRICE = 30, TREAD_PRICE = 45;
// (Weather bands live in the WEATHER map / weatherInfo() below, shared with the
// Arena. Band values, per PocketGP.weatherPct: 0 calm / 4 breezy / 9 wet / 15 squall.)
const NAME_IDEAS = ['Bit', 'Widget', 'Turbo', 'Pixel', 'Gadget', 'Scooter', 'Nibbles', 'Zippy', 'Crumb', 'Rocket', 'Pip', 'Wheelie'];
const MOOD_INFO = {
  4: { key: 'pumped', face: '😼', line: 'Streaking and stuffed. Engine purring.' },
  3: { key: 'happy', face: '😺', line: 'Fed and ready to zoom.' },
  2: { key: 'peckish', face: '🥺', line: 'Tummy rumbling. A snack would steady the paws.' },
  1: { key: 'grumpy', face: '😾', line: 'STARVING. The engine coughs and sulks.' },
};

// ------------------------------------------------------------ state
let PET = null, PROG = null, BRAIN = new Map(), TIERS = [], TRACKS = [];
// Selected pet's NN brain ({ kind, m, cache }) or null for a tabular pet —
// loaded once per refreshBrain via getNNBrain; drives the policy heatmap.
let NNBRAIN = null;
let GHOST = null, BOARDS = [], GHOST_MULT = null, PACK_INFO = null;
// Live ghost commit (commit-reveal seeding). While pending the brain is frozen
// on-chain (train/trainBatch/clearHead revert GhostPending) — the UI mirrors
// that with a banner + disabled buttons. Refreshed alongside the pet.
let GHOST_COMMIT = null;
// Per-PET ghost freeze: brainCommitted(selectedId). The commit races the pet
// snapshotted at commit, so ONLY that pet's Train/Clear-head is frozen — the
// wallet's other pets keep playing. GHOST_COMMIT stays wallet-level (settle).
let SELECTED_FROZEN = false;
// Fielding: when set, ARENA challenge/accept race THIS pet's brain while you pay
// the stake and split winnings 70% you / 30% owner. { tokenId, name } or null.
let fieldingCar = null;
let MY_SCOUTABLE = true;   // whether OTHERS may field your SELECTED pet (scoutableToken)
// Client-side SELECTED pet. There is no on-chain active-pet register anymore:
// the wallet plays ANY pet it owns by passing the tokenId, and which one the UI
// drives is a pure client choice persisted in localStorage.
const SELECTED_KEY = 'pgp-selected-pet';
let selectedId = 0n;   // 0n = the wallet owns no pet (show onboarding)
let SELECTED = 0;      // Number mirror of selectedId — the id every tx sends
function readSelectedId() {
  try { const raw = localStorage.getItem(SELECTED_KEY); return raw ? BigInt(raw) : 0n; } catch (e) { return 0n; }
}
function setSelectedId(id) {
  selectedId = BigInt(id || 0);
  SELECTED = Number(selectedId);
  try {
    if (selectedId) localStorage.setItem(SELECTED_KEY, selectedId.toString());
    else localStorage.removeItem(SELECTED_KEY);
  } catch (e) {}
}
/// Resolve the selected pet against what the wallet actually owns: keep the saved
/// choice if still owned, else fall back to the first owned token, else none.
async function resolveSelection() {
  const owned = await chOwnedTokens().catch(() => []);
  const ownedSet = new Set(owned.map(x => BigInt(x)));
  let want = readSelectedId();
  if (!want || !ownedSet.has(want)) want = owned.length ? BigInt(owned[0]) : 0n;
  setSelectedId(want);
  return selectedId;
}
const ensureSelected = resolveSelection;   // refreshPet's entry point
/// Point the client at the NEWEST owned token (after a hatch or a breed).
async function selectNewestOwned() {
  const owned = await chOwnedTokens().catch(() => []);
  setSelectedId(owned.length ? BigInt(owned[owned.length - 1]) : 0n);
  return selectedId;
}
let clockOffset = 0; // Date.now()/1000 - chainNow
let muted = localStorage.getItem('pgp-muted') === '1';
const rnd32 = () => (Math.random() * 4294967296) >>> 0;

function moodNow() {
  // client-side live mirror of the contract's _moodLevel
  const now = Date.now() / 1000 - clockOffset;
  const since = now - PET.fedTs;
  const sat = PET.satiation;
  if (since < sat) return PET.streak >= 2 ? 4 : 3;
  if (since < 2 * sat) return 2;
  return 1;
}
function fullnessFrac() {
  const now = Date.now() / 1000 - clockOffset;
  return Math.max(0, Math.min(1, 1 - (now - PET.fedTs) / PET.satiation));
}

// ------------------------------------------------------------ sound (unchanged art)
const SND = (() => {
  let ctx = null;
  function ac() { if (!ctx) try { ctx = new (window.AudioContext || window.webkitAudioContext)(); } catch (e) {} return ctx; }
  function tone(f0, f1, dur, type = 'square', gain = 0.035, when = 0) {
    if (muted) return;
    const c = ac(); if (!c) return;
    const t = c.currentTime + when;
    const o = c.createOscillator(), g = c.createGain();
    o.type = type; o.frequency.setValueAtTime(f0, t);
    if (f1 !== f0) o.frequency.exponentialRampToValueAtTime(Math.max(30, f1), t + dur);
    g.gain.setValueAtTime(gain, t); g.gain.exponentialRampToValueAtTime(0.0005, t + dur);
    o.connect(g).connect(c.destination); o.start(t); o.stop(t + dur + 0.02);
  }
  return {
    unlock() { ac()?.resume?.(); },
    bonk() { tone(140, 70, 0.09, 'square', 0.05); },
    goo() { tone(300, 90, 0.25, 'sawtooth', 0.03); },
    boost() { tone(300, 900, 0.18, 'square', 0.03); },
    rps() { tone(500, 500, 0.05, 'triangle'); tone(650, 650, 0.05, 'triangle', 0.035, 0.07); },
    finish() { [523, 659, 784].forEach((f, i) => tone(f, f, 0.1, 'square', 0.04, i * 0.09)); },
    fanfare() { [523, 659, 784, 1047].forEach((f, i) => tone(f, f, i === 3 ? 0.35 : 0.12, 'square', 0.05, i * 0.13)); },
    sad() { tone(330, 165, 0.4, 'sawtooth', 0.03); },
    feed() { tone(600, 900, 0.08, 'sine', 0.05); tone(900, 700, 0.08, 'sine', 0.04, 0.09); },
    chime() { [660, 880].forEach((f, i) => tone(f, f, 0.12, 'sine', 0.045, i * 0.1)); },
    count() { tone(440, 440, 0.09, 'square', 0.045); },
    go() { tone(880, 880, 0.22, 'square', 0.055); },
    click() { tone(700, 700, 0.03, 'sine', 0.02); },
  };
})();

// ------------------------------------------------------------ DOM utils
const $ = (id) => document.getElementById(id);
function el(html) { const d = document.createElement('div'); d.innerHTML = html.trim(); return d.firstChild; }
function toast(msg, ms = 2400) {
  document.querySelectorAll('.toast').forEach(t => t.remove());
  const t = el(`<div class="toast">${msg}</div>`);
  document.body.appendChild(t);
  setTimeout(() => t.remove(), ms);
}
function showModal(html, dismissable = true) {
  $('modalBox').innerHTML = html;
  $('modalOverlay').classList.add('show');
  $('modalOverlay').onclick = dismissable ? (e) => { if (e.target === $('modalOverlay')) closeModal(); } : null;
}
function closeModal() { $('modalOverlay').classList.remove('show'); if (window.TUT && TUT.active) tutRefreshSoon(); }
const esc = (s) => String(s).replace(/[&<>"]/g, c => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;' }[c]));
const pick = (a) => a[Math.floor(Math.random() * a.length)];

// Custom-error selector -> name for every contract the UI calls (generated from
// the forge ABIs with `cast sig`, 2026-09-28). A reverted tx's receipt carries
// no reason, so ui/rpc.js re-runs it as an eth_call and hands back the revert
// data; revertName() turns "0x3a81d6fc…" into "NotEnoughUsdc"-style names.
const ERR_NAMES = {'ca24b0c3': 'BadCurriculum', 'c85d9d6c': 'NotRegistry', '8e6884ac': 'TrialLocked', 'a192bf52': 'WagerUsed', '0329d54b': 'PetRetired', '08c379a0': 'Error', '0b96988a': 'BadFeeAsset', '10370eb3': 'BadSlot', '13be252b': 'InsufficientAllowance', '1690ae24': 'BadTrialSpec', '18e94886': 'BadStartCount', '1a124773': 'BadTip', '1b31cd43': 'NothingToCrank', '1bf15b6f': 'BadStake', '1e4e8002': 'SinkUnset', '1f88df9a': 'TrialCopy', '1fc5419c': 'TrackTooLarge', '1fc67efa': 'BadCount', '201b580a': 'SameToken', '21a9b143': 'BadTier', '233436ec': 'BadRefundWindow', '245ecf1b': 'NotWorldOwner', '2a5afd4d': 'PetGraduated', '2da573da': 'BadPair', '2db18732': 'BadSession', '2e0951af': 'NoBud', '2f059b33': 'VenueSet', '30cd7471': 'NotOwner', '31a4666d': 'BadRipenTicks', '33732379': 'StartsNotEquidistant', '3448109b': 'DuplicateTileClass', '3742d1f6': 'NotRefundable', '382ca1dc': 'GhostKindDisabled', '3df260ed': 'OpenWorld', '3f357dbd': 'BadReward', '40746f08': 'NoKindOps', '4182ac80': 'BadRake', '437a51b2': 'BadCarHp', '46593a5d': 'BadLine', '489bb47e': 'BadEventCount', '4a636d30': 'NotYours', '4d5e5fb3': 'NotMinted', '4da30fbd': 'CarryRequired', '4e487b71': 'Panic', '4ea981b6': 'BadFinishCount', '508dbf3d': 'BadTrack', '50cf3c74': 'NoWorld', '5274afe7': 'SafeERC20FailedOperation', '52fc6e76': 'NoDailies', '5a2f6278': 'NoGhostCommit', '5be06c52': 'BudPending', '5c86072c': 'SeedNotReady', '5e64dc4e': 'GhostPending', '62ca7531': 'OwnerFeeTooHigh', '646cf558': 'AlreadyClaimed', '665c1c57': 'NotListed', '674520b6': 'NoCode', '6d6d97d9': 'AlreadyEnrolled', '6e725855': 'BadChapter', '70d70610': 'TierLocked', '71154edd': 'NotYourPet', '717f0d68': 'PairLenMismatch', '738f6228': 'BadScript', '751a1cd0': 'NotWriter', '779a6f41': 'NotInvited', '78636683': 'AlreadyEntered', '787a22eb': 'NotRecorder', '7bbdd1c9': 'BadSource', '7fad5aea': 'NotEntryWorld', '82ce919e': 'WeekOpen', '8523b62a': 'BadState', '86e8da26': 'LineNotSet', '887bebe4': 'WrongWorld', '898acbe3': 'BadPar', '8b906c97': 'NotDeployer', '8ff14e0d': 'BadReveal', '9130404a': 'SelfPlay', '91d45a6a': 'KindOpsSet', '931eea18': 'NoCampaign', '93687c0b': 'NotCreator', '93983cd8': 'BadRungCount', '94e70fd6': 'ScriptedCar', '969bf728': 'NothingToClaim', '9cb89546': 'BadWinCondition', '9f852ee8': 'CopiedRung', '9fc77769': 'GhostWorld', '9fe46ccc': 'TrialInRungs', 'a0bfb276': 'NoGhost', 'a741a045': 'AlreadySet', 'ab6b5545': 'TooAliased', 'ac883d4f': 'NotOpenWorld', 'ae870d69': 'TooManyTileClasses', 'b06e552c': 'DailyPublishLimit', 'b2c9bc88': 'NotRevealed', 'b6362d1b': 'BadDailies', 'ba160f43': 'NotGame', 'bc7998fe': 'InsaneBar', 'bca35af6': 'NotEntered', 'bf571de4': 'KindTaken', 'bf8dddf6': 'ZeroBar', 'c1598e74': 'NoSuchTrack', 'c45abb28': 'RulesCodeChanged', 'c749b689': 'NotAParty', 'c95d6fc4': 'ModeGhostUnsupported', 'cb838638': 'NotPublisher', 'cbd95079': 'BrainNotFresh', 'd0404f85': 'NotExpired', 'd243750d': 'BadWorld', 'd34664d7': 'NotGhostWorld', 'd37db969': 'TooManyRaces', 'd5e744f8': 'SourceNotCertified', 'd8ac783b': 'NotYourBrain', 'd92e233d': 'ZeroAddress', 'da7557bc': 'NoPending', 'daaa9c4c': 'BadContent', 'db079630': 'BudIsCertified', 'dbd2ada3': 'TooFewPairs', 'dcc7d314': 'NotCampaign', 'de858d0c': 'UnboundTileClass', 'df31e03a': 'TreasuryAlreadySet', 'e4116f17': 'UnknownRules', 'e9f155db': 'AlreadyPosted', 'ea8e4eb5': 'NotAuthorized', 'eac82acc': 'IllegalScript', 'eae91a6d': 'DailyAlready', 'ed3ba6a6': 'Reentrant', 'ee72b06a': 'NotStale', 'ef108628': 'TourNotEnough', 'ef3de84a': 'DailyClosed', 'ef410eb0': 'AlreadyBound', 'f101972b': 'LearnerSet', 'f22ca9da': 'ZeroFeeToken', 'f4d678b8': 'InsufficientBalance', 'f75693b6': 'NoChallenge', 'f7ff588c': 'TourFull', 'f90368ad': 'ScriptNoFinish', 'fa062f42': 'BadTrack', 'fe000201': 'MatchDone', '2de02705': 'AlreadyIn', '8befff4b': 'BadMazeSpec', '7047d3dd': 'CodeChanged', '27a0bf4d': 'CoreBrain', 'c4d8244a': 'DailyMazeAlreadySet', 'f36efb6f': 'Full', '8e2cb6af': 'InsaneMultiple', '4ef677e1': 'KindOpsFailed', 'bb265736': 'LearnerFailed', 'f4ae2108': 'MatchesPending', '1c049dbe': 'MemImageOverlap', '83111d6a': 'NoDailyMaze', '633c22f6': 'NotBrainGhost', 'd0b32bf4': 'NotEnough', '9284508b': 'NotKindAuthor', 'e8543b13': 'NotRaceCaller', '5d0faef5': 'NotRaceReady', '9488aaa6': 'NotReady', 'b418bccc': 'NotRoller', '3ab720bf': 'NotRulesAuthor', '4b382e01': 'NotTrainer', 'b90cdbb1': 'NotTreasury', '530e7731': 'RaceDone', '12602548': 'RaceNotDone', '6b32dbf0': 'ResumableTraining', '40625c88': 'RulesTampered', '085de625': 'TooEarly', 'ecdd1c29': 'TooLate'};
function revertName(msg) {
  msg = String(msg || '');
  const ce = msg.match(/custom error (?:0x)?([0-9a-fA-F]{8})/i);
  if (ce && ERR_NAMES[ce[1].toLowerCase()]) return ERR_NAMES[ce[1].toLowerCase()];
  const rs = msg.match(/execution reverted: ([^,]+?)(?:,\s*data:|$)/i);
  if (rs && !/^custom error/i.test(rs[1])) return rs[1].slice(0, 70);
  const m = msg.match(/0x([0-9a-fA-F]{8})/);
  if (m && ERR_NAMES[m[1].toLowerCase()]) return ERR_NAMES[m[1].toLowerCase()];
  const r = msg.match(/reverted[:,]?\s*(.*)$/i);
  return r && r[1] ? r[1].slice(0, 60) : '';
}

// tx wrapper: busy toast + refresh
let txBusy = false;
async function sendTx(label, selector, types = [], args = [], to = null) {
  if (txBusy) throw new Error('busy');
  txBusy = true;
  try {
    const rec = await RPC.send(to || GAME(), selector, types, args);
    return rec;
  } catch (e) {
    // Friendly mapping for the NotRaceReady() revert (Wagers/Tournament gate the
    // fielded car on healthOf==3). The demo throws Error('not race-ready'); the
    // chain surfaces a generic revert, so the arena pre-flight below catches it
    // before the tx — this is the backstop for the demo path.
    if (/race[- ]?ready/i.test(e.message))
      toast("🔴 That car isn't race-ready. Duds lose 100-0, so build its record in league races first.");
    // GhostPending() freeze (train/trainBatch/clearHead while a commit is live).
    // The demo throws Error('ghost challenge pending — settle it first'); on
    // chain the disabled buttons pre-flight it, so this is the demo backstop.
    else if (/ghost.*pending|settle it first/i.test(e.message))
      toast('🕯 Ghost challenge in flight. Settle it first.');
    else {
      const nm = revertName(e.message);
      toast('⚠️ ' + label + ' failed: ' + (nm || e.message.slice(0, 80)));
    }
    throw e;
  } finally { txBusy = false; }
}
/// Anti-spam CDT fees (hatch 3 CDT, breed 2 CDT) move by transferFrom, so the
/// wallet must approve the spender first. On chain the allowance starts at 0;
/// the demo backend answers a boundless allowance so this is a no-op there.
async function ensureCdtAllowance(spender, amount) {
  const amt = BigInt(amount);
  if (amt <= 0n || !spender || !CDT()) return;
  let cur = 0n;
  try { [cur] = await RPC.call(CDT(), SEL.cdtAllowance, ['address', 'address'], [RPC.from, spender], ['uint256big']); }
  catch (e) { return; }   // no CDT surface (old backend) — let the downstream tx decide
  if (cur >= amt) return;
  await RPC.send(CDT(), SEL.cdtApprove, ['address', 'uint256'], [spender, amt.toString()]);
}

// ------------------------------------------------------------ USDC fee flows
// Every fee is USDC (6 decimals) moved by transferFrom straight into the
// q-racing Treasury: hatch 3 (PocketGP), Genesis starter 3, bud 1
// (WorldCampaign), breed 2 (Breeding). So every paid action is APPROVE THEN
// CALL: payUsdc() checks the balance, approves exactly the shortfall-free
// amount only when the spender's allowance is short, then runs the call. The
// demo backend mirrors the same ERC-20 surface on a practice USDC balance.
const USDC_DEC = 1_000_000n;
function fmtUsdc(v) {
  const n = typeof v === 'bigint' ? v : BigInt(v || 0);
  const whole = n / USDC_DEC, frac = (n % USDC_DEC).toString().padStart(6, '0').slice(0, 2);
  return `${whole.toLocaleString('en-US')}.${frac}`;
}
async function chUsdcBal(who) {
  if (!USDC()) return 0n;
  try { return (await RPC.call(USDC(), SEL.usdcBalanceOf, ['address'], [who || RPC.from], ['uint256big']))[0]; }
  catch (e) { return 0n; }
}
async function chUsdcAllowance(spender) {
  if (!USDC() || !spender) return 0n;
  try { return (await RPC.call(USDC(), SEL.usdcAllowance, ['address', 'address'], [RPC.from, spender], ['uint256big']))[0]; }
  catch (e) { return 0n; }
}
/// A fee read with a ruled fallback (the constant is code, not config).
async function chFee(addr, sel, fallback) {
  if (!addr) return fallback;
  try { return (await RPC.call(addr, sel, [], [], ['uint256big']))[0]; } catch (e) { return fallback; }
}
/// Local dev chain (anvil 31337) or the demo: the MockUSDC faucet is usable.
let DEV_CHAIN = null;
async function isDevChain() {
  if (window.NET_LABEL) return true;
  if (DEV_CHAIN !== null) return DEV_CHAIN;
  try { DEV_CHAIN = parseInt(await RPC.rpc('eth_chainId', []), 16) === 31337; } catch (e) { DEV_CHAIN = false; }
  return DEV_CHAIN;
}
/// Dev helper: mint test USDC from the MockUSDC faucet (anvil / demo only).
async function mintTestUsdc(whole = 100) {
  await RPC.send(USDC(), SEL.usdcMint, ['address', 'uint256'], [RPC.from, (BigInt(whole) * USDC_DEC).toString()]);
  SND.chime(); toast(`💵 +${whole} test USDC minted (MockUSDC faucet).`);
  renderUsdcPill();
}
/// Cost line for a modal: "<label> 3.00 USDC · you have X · allowance Y".
/// Fills `elId` asynchronously; resolves to { bal, allow }.
async function fillUsdcCost(elId, spender, amount, label) {
  const [bal, allow] = await Promise.all([chUsdcBal(), chUsdcAllowance(spender)]);
  const e = $(elId); if (!e) return { bal, allow };
  const short = bal < amount;
  const needApprove = allow < amount;
  e.innerHTML = `<div class="rewardLine"><span>${label}</span><b>${fmtUsdc(amount)} USDC</b></div>
    <div class="rec usdcNote" style="font-size:12px;color:var(--ink-dim);margin-top:4px">
      Wallet <b style="color:${short ? 'var(--coral)' : 'var(--ink)'}">${fmtUsdc(bal)} USDC</b> ·
      ${needApprove ? `<span style="color:var(--amber)">needs approval first (2 steps: approve → pay)</span>`
                    : `<span style="color:var(--mint)">already approved (1 step)</span>`}
      ${short ? ` · <b style="color:var(--coral)">not enough USDC</b>${await isDevChain() ? ` <button class="btn ghost small" data-mintusdc="1" style="padding:3px 8px;margin-left:4px">+100 test USDC</button>` : ''}` : ''}
      · paid to the q-racing Treasury</div>`;
  const mb = e.querySelector('[data-mintusdc]');
  if (mb) mb.onclick = async () => { mb.disabled = true; try { await mintTestUsdc(100); } catch (er) {} fillUsdcCost(elId, spender, amount, label); };
  return { bal, allow };
}
/// Approve-then-call. Throws (after a toast) if the wallet cannot cover it.
async function payUsdc(spender, amount, label, doCall) {
  const amt = BigInt(amount);
  if (amt > 0n && USDC()) {
    const bal = await chUsdcBal();
    if (bal < amt) {
      toast(`💵 ${label} costs ${fmtUsdc(amt)} USDC. You have ${fmtUsdc(bal)}.${(await isDevChain()) ? ' Mint test USDC from the 💵 pill.' : ''}`, 3600);
      throw new Error('insufficient USDC');
    }
    const allow = await chUsdcAllowance(spender);
    if (allow < amt) {
      toast(`🔏 Step 1/2: approving ${fmtUsdc(amt)} USDC for ${label}…`, 1800);
      try { await RPC.send(USDC(), SEL.usdcApprove, ['address', 'uint256'], [spender, amt.toString()]); }
      catch (e) { toast('⚠️ USDC approval failed: ' + String(e.message).slice(0, 60)); throw e; }
      toast(`✅ Approved. Step 2/2: ${label}…`, 1600);
    }
  }
  const r = await doCall();
  renderUsdcPill();
  return r;
}
async function renderUsdcPill() {
  const v = $('usdcVal'); if (!v) return;
  if (!USDC()) { v.parentElement.style.display = 'none'; return; }
  v.textContent = fmtUsdc(await chUsdcBal());
}
/// Wallet sheet (the 💵 pill): balance, what each fee costs, live allowances,
/// and the dev faucet on anvil / demo.
async function openWalletModal() {
  showModal(`<h2>💵 USDC wallet</h2><div class="sub">Reading balances…</div>`);
  const dev = await isDevChain();
  const bal = await chUsdcBal();
  const rows = [
    ['Hatch a wild egg', GAME(), await chFee(GAME(), SEL.petPrice, 3_000_000n)],
    ['Genesis starter', GENESIS(), await chFee(GENESIS(), SEL.genMintFee, 3_000_000n)],
    ['Bud into a world', RPC.addr.worldCampaign, await chFee(RPC.addr.worldCampaign, SEL.budFee, 1_000_000n)],
    ['Breed a foal', BREEDING(), await chFee(BREEDING(), SEL.breedFee, 2_000_000n)],
  ].filter(r => r[1]);
  const allows = await Promise.all(rows.map(r => chUsdcAllowance(r[1])));
  showModal(`
    <h2>💵 USDC wallet</h2>
    <div class="sub">Every fee in the game is USDC, paid straight to the q-racing <b>Treasury</b>
      (protocol-owned liquidity; its yield funds the weekly Monday pot). Each paid action asks for an
      <b>approval</b> first when the contract's allowance is short, then the call itself.</div>
    <div class="rewardLine" style="margin-top:10px"><span>Balance</span><b>${fmtUsdc(bal)} USDC</b></div>
    <div class="sectionTitle" style="margin:14px 0 6px">Fees &amp; allowances</div>
    ${rows.map((r, i) => `<div class="rewardLine"><span>${r[0]} · <b>${fmtUsdc(r[2])}</b></span>
      <b style="color:${allows[i] >= r[2] ? 'var(--mint)' : 'var(--ink-dim)'}">${allows[i] >= r[2] ? 'approved ' : 'allowance '}${fmtUsdc(allows[i])}</b></div>`).join('')}
    ${CDT() ? `<div class="sectionTitle" style="margin:14px 0 6px">Other tokens</div>
      <div class="rewardLine"><span title="Membrane's CDT: an asset community worlds and Inverted Ghosts can price their dailies / bud fees in">🔷 CDT</span><b id="wCdt">…</b></div>
      <div class="rewardLine"><span>🪙 BYTES</span><b>${PET.bytes}</b></div>` : ''}
    ${dev ? `<div class="sub" style="margin-top:12px;border-left:3px solid var(--amber);padding-left:10px">
      <b>Dev faucet.</b> ${window.NET_LABEL ? 'Practice USDC for the demo.' : 'This local chain runs <b>MockUSDC</b> (anvil), whose <code>mint</code> is open to anyone.'}</div>` : ''}
    <div class="modalBtns">
      <button class="btn ghost" id="mCancel">Close</button>
      ${dev && CDT() ? `<button class="btn ghost" id="mMintCdt">+100 test CDT</button>` : ''}
      ${dev ? `<button class="btn mint" id="mMint">+100 test USDC</button>` : ''}
    </div>`);
  $('mCancel').onclick = closeModal;
  if (CDT()) { try { const [c] = await RPC.call(CDT(), SEL.cdtBalanceOf, ['address'], [RPC.from], ['uint256big']); if ($('wCdt')) $('wCdt').textContent = (Number(c / 10n ** 16n) / 100).toFixed(2); } catch (e) {} }
  // MockCDT (anvil) is a Bytes clone whose mint is the deployer's (= this dev account)
  if ($('mMintCdt')) $('mMintCdt').onclick = async () => { try { await RPC.send(CDT(), SEL.usdcMint, ['address', 'uint256'], [RPC.from, (100n * 10n ** 18n).toString()]); SND.chime(); toast('🔷 +100 test CDT.'); } catch (e) { toast('⚠️ CDT faucet: ' + (revertName(e.message) || 'only the deployer can mint MockCDT')); } openWalletModal(); };
  if (dev) $('mMint').onclick = async () => { $('mMint').disabled = true; try { await mintTestUsdc(100); } catch (e) {} openWalletModal(); };
}
async function refreshPet() {
  await ensureSelected();   // SELECTED = the pet this client is playing
  PET = await chGetPetCard(SELECTED || 0);
  clockOffset = Date.now() / 1000 - PET.chainNow;
  PET.bytes = await chBytesBal();
  PROG = SELECTED ? await chGetProgress(SELECTED) : { trophies: Array(8).fill(0), bestSteps: Array(8).fill(0) };
  try { MY_SCOUTABLE = SELECTED ? await chTokenScoutable(SELECTED) : true; } catch (e) { MY_SCOUTABLE = true; }
  // Finish-reliability rating (0 UNRATED / 1 DUD / 2 MARGINAL / 3 HEALTHY).
  try { PET.health = SELECTED ? (await RPC.call(GAME(), SEL.healthOfToken, ['uint256'], [SELECTED], ['uint8']))[0] : 0; }
  catch (e) { PET.health = localHealthHeuristic(); }
  GHOST_COMMIT = await chGhostCommit();   // null on backends without commit-reveal
  // Per-PET ghost freeze: only the COMMITTED pet's brain is frozen — the
  // wallet's other pets keep playing. brainCommitted is the authoritative bit;
  // fall back to comparing the commit's playerId.
  PET.frozen = false;
  try { PET.frozen = SELECTED ? (await RPC.call(GAME(), SEL.brainCommitted, ['uint256'], [SELECTED], ['bool']))[0] : false; }
  catch (e) { PET.frozen = !!(GHOST_COMMIT && GHOST_COMMIT.pending && Number(GHOST_COMMIT.playerId || 0) === SELECTED); }
  // Race-day weather (deterministic, shared per day) + owned pit items —
  // consumables are per-PET (tokenId-keyed), so they follow the selection.
  try { PET.weather = (await RPC.call(GAME(), SEL.weatherPct, [], [], ['uint8']))[0]; } catch (e) { PET.weather = 0; }
  try { PET.tonics = SELECTED ? (await RPC.call(GAME(), SEL.tonics, ['uint256'], [SELECTED], ['uint16']))[0] : 0; } catch (e) { PET.tonics = 0; }
  try { PET.treads = SELECTED ? (await RPC.call(GAME(), SEL.treads, ['uint256'], [SELECTED], ['uint16']))[0] : 0; } catch (e) { PET.treads = 0; }
  // Lineage generation for the pedigree chip. Guarded for pre-breeding deploys.
  PET.token = SELECTED; PET.generation = 0;
  if (SELECTED && RPC.addr && RPC.addr.breeding) {
    try { const l = await RPC.call(BREEDING(), SEL.lineage, ['uint256'], [SELECTED], ['uint256big', 'uint256big', 'uint']); PET.generation = l[2]; } catch (e) {}
  }
}
async function refreshBrain() {
  BRAIN = await chGetBrain();
  try { NNBRAIN = await chGetNNBrain(); } catch (e) { NNBRAIN = null; }   // pre-NN deploys: tabular only
}

// ------------------------------------------------------------ pet card
// Scanned livery wins over stock paint; both feed the pet panel AND the race
// car (carMeta reads petColor for car 0), so one override recolors everything.
function petColor() { const l = LIVERY.get(); return (l && l.body) || PAINTS[PET?.paint || 0]; }
let petAnimT = 0, feedBurst = 0;
function shade(hex, amt) {
  const n = parseInt(hex.slice(1), 16);
  const f = (v) => Math.max(0, Math.min(255, v + amt));
  return `rgb(${f(n >> 16)},${f((n >> 8) & 255)},${f(n & 255)})`;
}
// ---- Birth (budding) animation (DEV-NOTES UI queue, owner 2026-09-04): a
// droplet drips from a glowing sphere of energy (the parent's frozen weights —
// every droplet the same water), hits the ground as a puddle, and the puddle
// forms into the pet. ~2.5s on the petCanvas, driven by drawPet's 33ms tick;
// tap/click skips; prefers-reduced-motion = instant (no animation at all).
let BIRTH = null;   // { t0, dur } while playing
const BIRTH_MS = 2500;
function prefersReducedMotion() {
  try { return !!(window.matchMedia && matchMedia('(prefers-reduced-motion: reduce)').matches); } catch (e) { return false; }
}
function playBirthAnim() {
  const cv = $('petCanvas');
  if (!cv || prefersReducedMotion() || !cv.offsetParent) { BIRTH = null; return false; }
  if (!cv.dataset.birthSkip) {
    cv.dataset.birthSkip = '1';
    cv.addEventListener('pointerdown', (e) => { if (BIRTH) { BIRTH = null; e.stopImmediatePropagation(); } }, true);
  }
  BIRTH = { t0: performance.now(), dur: BIRTH_MS };
  return true;
}
const easeOutBack = (t) => { const c = 1.9; return 1 + (c + 1) * Math.pow(t - 1, 3) + c * Math.pow(t - 1, 2); };
/// Draws the birth scene under the pet and returns the pet's formation factor
/// k in [0,1] (0 = not yet formed, 1 = fully formed / animation over).
function drawBirth(ctx, W, H) {
  const el = performance.now() - BIRTH.t0;
  if (el >= BIRTH.dur) { BIRTH = null; return 1; }
  const T = el / 1000, col = petColor();
  const sx = W / 2, sy = H * 0.17, sr = 30, gy = H * 0.82;
  const seg = (a, b) => Math.max(0, Math.min(1, (T - a) / (b - a)));
  // 1) the sphere of energy: fades in, breathes, fades out as the pet forms
  const sa = seg(0, 0.25) * (1 - seg(1.75, 2.35));
  if (sa > 0) {
    const pr = sr * (1 + 0.06 * Math.sin(T * 9));
    ctx.save(); ctx.globalAlpha = sa;
    const glow = ctx.createRadialGradient(sx, sy, pr * 0.2, sx, sy, pr * 2.6);
    glow.addColorStop(0, 'rgba(200,245,255,.55)'); glow.addColorStop(1, 'rgba(89,213,255,0)');
    ctx.fillStyle = glow; ctx.beginPath(); ctx.arc(sx, sy, pr * 2.6, 0, 7); ctx.fill();
    const core = ctx.createRadialGradient(sx - pr * 0.3, sy - pr * 0.3, 2, sx, sy, pr);
    core.addColorStop(0, '#ffffff'); core.addColorStop(0.45, '#bff4ff'); core.addColorStop(1, 'rgba(89,213,255,.85)');
    ctx.fillStyle = core; ctx.beginPath(); ctx.arc(sx, sy, pr, 0, 7); ctx.fill();
    ctx.strokeStyle = 'rgba(255,255,255,.35)'; ctx.lineWidth = 1.5;
    for (let i = 0; i < 3; i++) { ctx.beginPath(); ctx.ellipse(sx, sy, pr * 0.95, pr * (0.25 + 0.3 * i), T * (0.8 + i * 0.4), 0, 7); ctx.stroke(); }
    ctx.restore();
  }
  const drop = (x, y, r, stretch) => {   // teardrop: round bottom, pointed top
    ctx.beginPath();
    ctx.moveTo(x, y - r * stretch);
    ctx.bezierCurveTo(x + r * 0.9, y - r * 0.4, x + r, y + r * 0.9, x, y + r);
    ctx.bezierCurveTo(x - r, y + r * 0.9, x - r * 0.9, y - r * 0.4, x, y - r * stretch);
    const g = ctx.createLinearGradient(x, y - r * stretch, x, y + r);
    g.addColorStop(0, '#dff8ff'); g.addColorStop(1, col);
    ctx.fillStyle = g; ctx.fill();
    ctx.fillStyle = 'rgba(255,255,255,.7)'; ctx.beginPath(); ctx.arc(x - r * 0.3, y + r * 0.1, r * 0.2, 0, 7); ctx.fill();
  };
  // 2) a droplet swells at the sphere's underside, then 3) falls
  if (T >= 0.3 && T < 0.9) {
    const g = seg(0.3, 0.9);
    drop(sx, sy + sr + g * 14, 4 + g * 7, 1.6 + g * 0.8);
  } else if (T >= 0.9 && T < 1.35) {
    const f = seg(0.9, 1.35), y = sy + sr + 14 + (gy - 11 - sy - sr - 14) * f * f;
    drop(sx, y, 11, 2.4 + f * 1.2);
  }
  // 4) splash: puddle spreads, a crown of droplets arcs out
  if (T >= 1.35) {
    const p = seg(1.35, 1.7), shrink = seg(1.9, 2.5);
    const pw = (12 + 118 * (1 - Math.pow(1 - p, 3))) * (1 - 0.35 * shrink), ph = 8 + 8 * p;
    ctx.save(); ctx.globalAlpha = 1 - shrink;
    const pg = ctx.createRadialGradient(sx, gy, 2, sx, gy, pw);
    pg.addColorStop(0, '#dff8ff'); pg.addColorStop(0.35, col); pg.addColorStop(1, shade(col, -40));
    ctx.fillStyle = pg; ctx.beginPath(); ctx.ellipse(sx, gy, pw, ph, 0, 0, 7); ctx.fill();
    ctx.strokeStyle = 'rgba(223,248,255,.6)'; ctx.lineWidth = 2;
    ctx.beginPath(); ctx.ellipse(sx, gy, pw * (0.6 + 0.5 * p), ph * (0.6 + 0.5 * p), 0, 0, 7); ctx.globalAlpha = (1 - p) * 0.8; ctx.stroke();
    ctx.globalAlpha = 1;
    const cT = T - 1.35;
    if (cT < 0.6) for (let i = 0; i < 9; i++) {
      const a = Math.PI * (0.12 + 0.76 * i / 8), v = 150 + (i % 3) * 40;
      const x = sx + Math.cos(a) * v * cT * (i % 2 ? 1 : -1), y = gy - Math.sin(a) * v * cT + 520 * cT * cT;
      if (y > gy) continue;
      ctx.fillStyle = col; ctx.beginPath(); ctx.arc(x, y, 3.5 - cT * 4, 0, 7); ctx.fill();
    }
    ctx.restore();
  }
  // skip hint
  ctx.save(); ctx.globalAlpha = 0.55 * (1 - seg(2.1, 2.5)); ctx.fillStyle = '#9aa7d6';
  ctx.font = '600 13px sans-serif'; ctx.textAlign = 'right'; ctx.fillText('tap to skip', W - 12, H - 10); ctx.restore();
  // 5) the puddle rises and forms into the pet
  return T < 1.7 ? 0 : easeOutBack(seg(1.7, 2.5));
}
function drawPet() {
  const cv = $('petCanvas'); if (!cv || !PET) return;
  const ctx = cv.getContext('2d');
  const W = cv.width, H = cv.height;
  petAnimT += 0.033;
  const m = moodNow();
  const bob = Math.sin(petAnimT * (m === 4 ? 6 : m === 1 ? 1.4 : 3)) * (m === 1 ? 2.5 : 5);
  ctx.clearRect(0, 0, W, H);
  let birthK = 1;
  if (BIRTH) {
    birthK = drawBirth(ctx, W, H);
    if (birthK <= 0) return;
    if (birthK < 1) {   // grow up out of the puddle: squash-and-stretch from the ground line
      ctx.save();
      ctx.globalAlpha = Math.min(1, birthK * 1.4);
      ctx.translate(W / 2, H * 0.82);
      ctx.scale(0.55 + 0.45 * birthK, Math.max(0.02, birthK));
      ctx.translate(-W / 2, -H * 0.82);
    }
  }
  ctx.fillStyle = 'rgba(0,0,0,.35)';
  ctx.beginPath(); ctx.ellipse(W / 2, H * 0.82, 130, 18, 0, 0, 7); ctx.fill();
  const cx = W / 2, cy = H * 0.55 + bob;
  ctx.fillStyle = '#0a0e1e';
  for (const wx of [-95, 95]) { ctx.beginPath(); ctx.roundRect(cx + wx - 22, cy + 42, 44, 46, 12); ctx.fill(); }
  const grad = ctx.createLinearGradient(0, cy - 70, 0, cy + 80);
  grad.addColorStop(0, petColor()); grad.addColorStop(1, shade(petColor(), -35));
  ctx.fillStyle = grad;
  ctx.beginPath(); ctx.roundRect(cx - 130, cy - 45, 260, 115, 34); ctx.fill();
  // player-made wrap over the body (visor/eyes draw on top — it stays a critter)
  const pskin = liverySkinImg(LIVERY.get());
  if (pskin) {
    ctx.save();
    ctx.beginPath(); ctx.roundRect(cx - 130, cy - 45, 260, 115, 34); ctx.clip();
    ctx.drawImage(pskin, cx - 130, cy - 45, 260, 115);
    ctx.restore();
  }
  ctx.fillStyle = shade(petColor(), -15);
  ctx.beginPath(); ctx.roundRect(cx - 80, cy - 85, 160, 70, 26); ctx.fill();
  ctx.fillStyle = '#0d1430';
  ctx.beginPath(); ctx.roundRect(cx - 66, cy - 74, 132, 48, 18); ctx.fill();
  const blink = Math.sin(petAnimT * 1.7) > 0.97 ? 0.15 : 1;
  const eyeH = 16 * blink * (m === 2 ? 0.6 : 1);
  ctx.fillStyle = '#eef2ff';
  for (const ex of [-30, 30]) { ctx.beginPath(); ctx.ellipse(cx + ex, cy - 50, 13, Math.max(2.5, eyeH), 0, 0, 7); ctx.fill(); }
  if (blink > 0.5) {
    ctx.fillStyle = '#0b1020';
    const look = Math.sin(petAnimT * 0.9) * 4;
    for (const ex of [-30, 30]) { ctx.beginPath(); ctx.arc(cx + ex + look, cy - 49, 5, 0, 7); ctx.fill(); }
  }
  if (m === 1) { // grumpy brows
    ctx.strokeStyle = '#eef2ff'; ctx.lineWidth = 4; ctx.lineCap = 'round';
    ctx.beginPath(); ctx.moveTo(cx - 42, cy - 66); ctx.lineTo(cx - 18, cy - 58); ctx.stroke();
    ctx.beginPath(); ctx.moveTo(cx + 42, cy - 66); ctx.lineTo(cx + 18, cy - 58); ctx.stroke();
  }
  ctx.strokeStyle = '#0d1430'; ctx.lineWidth = 5; ctx.lineCap = 'round';
  ctx.beginPath();
  if (m >= 3) ctx.arc(cx, cy + 18, 26, 0.15 * Math.PI, 0.85 * Math.PI);
  else if (m === 2) { ctx.moveTo(cx - 20, cy + 30); ctx.lineTo(cx + 20, cy + 30); }
  else ctx.arc(cx, cy + 52, 24, 1.2 * Math.PI, 1.8 * Math.PI);
  ctx.stroke();
  ctx.fillStyle = '#ffe9a8';
  for (const ex of [-105, 105]) { ctx.beginPath(); ctx.arc(cx + ex, cy + 8, 9, 0, 7); ctx.fill(); }
  if (m === 1) { // coughing smoke
    for (let i = 0; i < 3; i++) {
      const pi = ((petAnimT * 0.5) + i / 3) % 1;
      ctx.fillStyle = `rgba(90,90,110,${(1 - pi) * 0.6})`;
      ctx.beginPath(); ctx.arc(cx - 150 - pi * 40, cy + 45 - pi * 20, 8 + pi * 12, 0, 7); ctx.fill();
    }
  } else {
    for (let i = 0; i < 3; i++) {
      const pi = ((petAnimT * (m === 4 ? 1.6 : 0.8)) + i / 3) % 1;
      ctx.fillStyle = `rgba(154,167,214,${(1 - pi) * 0.5})`;
      ctx.beginPath(); ctx.arc(cx - 150 - pi * 46, cy + 45 - pi * 26, 6 + pi * 9, 0, 7); ctx.fill();
    }
  }
  if (feedBurst > 0) {
    feedBurst -= 0.033;
    ctx.font = '26px sans-serif'; ctx.globalAlpha = Math.min(1, feedBurst);
    ctx.fillText('🍩', cx - 12, cy - 105 - (1 - feedBurst) * 30);
    ctx.globalAlpha = 1;
  }
  if (birthK < 1) ctx.restore();
}

// ---- Maze-IQ visuals: brain-fill gauge + per-session line chart.
// Ported from membrane-app's Racing components (IQProgressChart/TrackIQMetric).
// The metric is TRACK KNOWLEDGE: the share of distinct situations reachable on
// the circuits you have UNLOCKED that the brain has actually learned. Dividing
// by all 625 theoretical states buried real progress (learning the whole
// Rookie maze read as 2%); dividing by what the pet can currently meet makes
// the line move when the player feels it should. Unlocking a new tier grows
// the denominator, so the line dips: honestly, there is new track to learn.
let _covCache = null;   // { sig, set } — rebuilt when the unlock set changes
function reachableStateSet() {
  const sig = TRACKS.map((t, i) => tierUnlocked(i) ? 1 : 0).join('');
  if (_covCache && _covCache.sig === sig) return _covCache.set;
  const set = new Set();
  for (let i = 0; i < TRACKS.length; i++) {
    if (!tierUnlocked(i)) continue;
    const t = TRACKS[i];
    for (let y = 0; y < t.h; y++) for (let x = 0; x < t.w; x++)
      if (!t.grid[y][x].wall) set.add(stateHashJS(t, x, y, 1));
  }
  _covCache = { sig, set };
  return set;
}
function trackCoveragePct() {
  const set = reachableStateSet();
  if (!set.size) return 0;
  let seen = 0;
  for (const h of set) if (BRAIN.has(h)) seen++;
  return seen / set.size * 100;
}
function iqHistKey() {
  return `pgp-iqhist3:${window.NET_LABEL ? 'demo' : 'chain'}:${Number(SELECTED || 0)}`;
}
function iqHistLoad() {
  try { return JSON.parse(localStorage.getItem(iqHistKey())) || []; } catch (e) { return []; }
}
function recordIqPoint(bp) {
  const h = iqHistLoad();
  h.push({ st: bp.statesSeen, cov: Math.round(trackCoveragePct() * 10) / 10, conf: bp.avgConfidence });
  while (h.length > 60) h.shift();   // keep the chart readable and the save small
  try { localStorage.setItem(iqHistKey(), JSON.stringify(h)); } catch (e) {}
}

// Two lenses on the same brain. During a training session the question is
// "did we learn THIS track", so gauge + chart show coverage of the unlocked
// circuits. Everywhere else the question is lifetime scale, so they show
// progress against all 625 situations a brain can ever meet.
function iqTrainingLens() {
  const raceTab = $('tabBtn-race');
  return !!(R && R.training && raceTab && raceTab.classList.contains('active'));
}

function renderIqVisuals() {
  const training = iqTrainingLens();
  const bp = brainSummary(BRAIN);
  const pct = training ? trackCoveragePct() : bp.statesSeen / 625 * 100;
  const fg = document.querySelector('#brainGauge .fg');
  if (fg) fg.style.clipPath = `inset(${Math.max(0, 100 - pct)}% 0 0 0)`;
  const pv = $('iqPctVal');
  if (pv) pv.textContent = training ? Math.round(pct) + '%' : `${bp.statesSeen}/625`;
  const gauge = $('brainGauge');
  if (gauge) gauge.title = training
    ? 'Track knowledge: the share of situations on your unlocked circuits the brain has learned this far. Unlocking a new circuit adds fresh dark territory.'
    : 'Maze IQ: situations learned out of the 625 a brain can ever meet across every maze in the game. A situation is the pattern of walls, goo and boosts the car sees around it. The brain lights up as it learns.';

  const cv = $('iqChart');
  if (!cv) return;
  const ctx = cv.getContext('2d');
  const W = cv.width, H = cv.height, padL = 4, padR = 4, padT = 8, padB = 6;
  ctx.clearRect(0, 0, W, H);
  // faint horizontal gridlines at 25/50/75%
  ctx.strokeStyle = 'rgba(42,55,104,.6)'; ctx.lineWidth = 1;
  for (const g of [0.25, 0.5, 0.75]) {
    const y = padT + (H - padT - padB) * (1 - g);
    ctx.beginPath(); ctx.moveTo(padL, y); ctx.lineTo(W - padR, y); ctx.stroke();
  }
  // series: virtual 0-origin, then one point per recorded session
  const hist = iqHistLoad();
  const pts = [{ st: 0, cov: 0, conf: 0 }, ...hist];
  if (hist.length === 0) {
    ctx.fillStyle = 'rgba(154,167,214,.75)';
    ctx.font = '600 12px sans-serif'; ctx.textAlign = 'center';
    ctx.fillText('train to chart progress', W / 2, H / 2 + 4);
    ctx.textAlign = 'left';
    return;
  }
  const ptIq = training ? (p) => p.cov || 0 : (p) => (p.st || 0) / 625 * 100;
  const yMax = Math.max(10, ...pts.map(ptIq), ...pts.map(p => p.conf || 0)) * 1.08;
  const X = (i) => padL + (W - padL - padR) * (pts.length === 1 ? 0 : i / (pts.length - 1));
  const Y = (v) => padT + (H - padT - padB) * (1 - v / yMax);
  const line = (val, color, width) => {
    ctx.strokeStyle = color; ctx.lineWidth = width;
    ctx.beginPath();
    pts.forEach((p, i) => { const y = Y(val(p)); i ? ctx.lineTo(X(i), y) : ctx.moveTo(X(i), y); });
    ctx.stroke();
  };
  line((p) => p.conf || 0, 'rgba(180,139,255,.55)', 1.25);   // confidence, quiet
  line(ptIq, 'rgba(78,240,178,.95)', 2);                     // knowledge, the story
  // end-point dot on the knowledge line
  const lx = X(pts.length - 1), ly = Y(ptIq(pts[pts.length - 1]));
  ctx.fillStyle = '#4ef0b2'; ctx.beginPath(); ctx.arc(lx, ly, 3, 0, 7); ctx.fill();
  // legend, top-right: name the two lines so nobody has to guess
  ctx.font = '600 10.5px sans-serif'; ctx.textAlign = 'right';
  const label = training ? 'track knowledge' : 'maze IQ';
  ctx.fillStyle = '#4ef0b2'; ctx.fillText(label, W - 8, padT + 8);
  ctx.fillStyle = 'rgba(180,139,255,.85)'; ctx.fillText('confidence', W - 8, padT + 20);
  ctx.textAlign = 'left';
}

/// FINISH-RELIABILITY, not speed class. Research (research/photo-finish-live.md
/// appendix) proved engine skill is BIMODAL: every converged brain finds the
/// SAME racing line, so healthy-vs-healthy is a genuine coin flip and
/// healthy-vs-dud is 100-0 — there are NO intermediate speed classes. The old
/// "X-class runner" copy (the deleted petDiagnosis 'classed' branch, with its
/// best*100 <= par*150 tiering) implied a speed spectrum that does not exist
/// and was factually wrong. The real axis is whether a runner reliably
/// FINISHES, phrased in life-stage language (never "bad"):
///   🟢 Race-ready (HEALTHY, code 3) — finishes ≥75% of its recent races
///   🟡 In training (MARGINAL code 2, or UNRATED code 0 that HAS trained) —
///      still building a finish record; the fix is more league races + training
///   🔴 Needs a fresh start (DUD, code 1) — has trained a lot and raced, yet
///      never finishes: a confident wrong loop that more training cannot fix;
///      clearHead ("send it back to school") is the cure
///   ⚪ Unrated (UNRATED, code 0, no training yet) — not enough data to judge
/// The code is authoritative from PocketGP.healthOf(); PET.health caches it.
const BADGES = {
  4: { key: 'retired',  icon: '🐎', label: 'Retired to stud',
       tip: 'Has bred. Barred from league, wagers and tournaments, but still scoutable and breeds forever. Its racing days are done; the bloodline carries on.' },
  3: { key: 'ready',    icon: '🟢', label: 'Race-ready',
       tip: 'This badge tracks one thing: does it finish races. This one does, reliably. Healthy runners all find the same racing line, so any duel between two of them is a true coin flip.' },
  2: { key: 'training', icon: '🟡', label: 'In training',
       tip: 'The badge tracks finish reliability, and this runner has no real record yet. About 4 league finishes earn a rating. Training sharpens the brain but does not count toward the record.' },
  1: { key: 'dud',      icon: '🔴', label: 'Needs a fresh start',
       tip: 'Trained hard, raced plenty, never finishes. It drives a confident wrong loop that more training cannot fix. Send it back to school in the Garage for a clean slate.' },
  0: { key: 'unrated',  icon: '⚪', label: 'Unrated',
       tip: 'No race record yet. The badge rates finish reliability, and only league races build the record. Train it, then race it.' },
};
/// Map the healthOf code (+ training) to a badge. UNRATED splits by life stage:
/// a pet that has trained is "in training" (🟡); one that has not is "unrated"
/// (⚪). States map 3 / (2 or 0-with-training) / 1 / 0, per the spec.
function petBadge() {
  let h = (PET && PET.health != null) ? PET.health : 0;
  if (h === 0 && PET && PET.trainRaces > 0) h = 2;   // 0-with-training → In training
  return BADGES[h] || BADGES[0];
}
/// Fallback when healthOf() is missing (old deployments / a backend without the
/// view): approximate the code from local data so the UI never breaks boot.
/// Both the chain and the demo expose healthOf, so this is a safety net only.
function localHealthHeuristic() {
  const hasFinish = PROG && PROG.bestSteps.some(x => x > 0);
  if (!hasFinish && PET.races >= 6 && PET.trainRaces >= 60) return 1;   // DUD
  if (hasFinish && PET.races >= 4) return 3;                            // HEALTHY-ish
  if (PET.races > 0 || PET.trainRaces > 0) return 2;                    // MARGINAL / in training
  return 0;                                                             // UNRATED
}

function renderPetPanel() {
  if (!PET) return;
  const bp = brainSummary(BRAIN);
  renderIqVisuals();
  const m = moodNow();
  $('petNameEl').textContent = PET.name || '—';
  // The tutorial (T1) borrows the moodline to make the pet "react"; leave it be.
  if (!(window.TUT && TUT.moodHold))
    $('moodLine').innerHTML = `${MOOD_INFO[m].face} <b>${MOOD_INFO[m].key[0].toUpperCase() + MOOD_INFO[m].key.slice(1)}</b> · ${MOOD_INFO[m].line}`;
  const f = fullnessFrac();
  $('bellyFill').style.width = (f * 100) + '%';
  $('bellyVal').textContent = Math.round(f * 100) + '%';
  $('brainFill').style.width = bp.mappedPct + '%';
  $('brainVal').textContent = bp.statesSeen + 'st';
  $('confFill').style.width = bp.avgConfidence + '%';
  $('confVal').textContent = bp.avgConfidence + '%';
  const snackCost = SNACK_PRICE[PET.upgrades[0]];
  $('feedBtn').disabled = PET.bytes < snackCost;
  $('feedBtn').innerHTML = `🍩 Feed <small style="font-weight:600">(${snackCost}🪙)</small>`;
  // Pending ghost commit: only the COMMITTED pet's brain is frozen on-chain
  // (GhostPending()); the banner shows for any wallet-level pending commit,
  // but Train only locks when the SELECTED pet is the committed one.
  const ghostPending = !!(GHOST_COMMIT && GHOST_COMMIT.pending);
  const frozen = !!(PET && PET.frozen);
  const retired = !!(PET && PET.health === 4);
  // A retired stud's brain is the bloodline PRODUCT — sealed forever (training
  // and clearHead revert on-chain). Disable Train with that framing; the ghost
  // in-flight freeze takes precedence when both apply.
  $('trainBtn').disabled = frozen || retired;
  $('trainBtn').title = frozen ? '🕯 Ghost challenge in flight for this pet. Settle it first.'
    : retired ? "A stud's instincts are sealed. Its brain is the bloodline product." : '';
  const gpb = $('ghostPendingBanner');
  if (gpb) {
    if (ghostPending) {
      gpb.style.display = '';
      gpb.innerHTML = `<div><b>🕯 Ghost challenge in flight. Settle it first.</b>
        <div class="rec" style="margin-top:2px">Stake ${GHOST_COMMIT.stake} BYTES at
        <b>${(GHOST_COMMIT.multPct / 100).toFixed(2)}×</b>${GHOST_COMMIT.targetBlock > 0
          ? ` · dice lock at block <b>${GHOST_COMMIT.targetBlock}</b>` : ''}.
        Training for the committed pet is frozen until it settles (anyone may
        settle); your other pets keep playing.</div></div>
        <button class="btn amber small" id="settleNowBtn">Settle now</button>`;
      const sb = $('settleNowBtn'); if (sb) sb.onclick = () => { SND.click(); settleGhostNow(); };
    } else { gpb.style.display = 'none'; gpb.innerHTML = ''; }
  }
  // Finish-reliability badge chip beside the name (life-stage language, per the
  // BADGES map). NOT a speed class — see the comment above petBadge().
  const badge = petBadge();
  const be = $('petBadge');
  if (be) { be.textContent = `${badge.icon} ${badge.label}`; be.title = badge.tip; be.className = 'petBadge b-' + badge.key; }
  let hint;
  if (!bp.statesSeen) hint = `${esc(PET.name)} has never seen a maze. Hit <b>Train</b>. Every session rewires the little on-chain brain.`;
  else if (PET.health === 1) hint = `<b style="color:var(--coral)">${esc(PET.name)} has picked up habits school can't fix.</b> Plenty of practice, races entered, yet it never finishes. About 1 brain in 5 wires itself into a confident wrong loop; more training will not help. <b>Send it back to school</b> (Garage → Send it back to school) for a clean slate.`;
  else if (m <= 2) hint = `A snack before racing steadies the paws. Hungry runners take random wrong turns.`;
  else if (PET.health === 3) hint = `<b style="color:var(--mint)">${esc(PET.name)} is race-ready.</b> It finishes reliably, and every duel against another healthy runner is a real coin flip. Field it in the Arena.`;
  else hint = `${esc(PET.name)} is earning its <b>reliability badge</b>: about <b>4 league finishes</b> to get rated. Training sharpens the brain, but only <b>league races</b> build the record. Hover the badge for what it means.`;
  // Lineage chip: a bred pet shows its generation + the cooled-schedule note.
  let lineageNote = '';
  if (PET.generation > 0)
    lineageNote = `<div class="rec" style="color:var(--ink-dim);margin-bottom:4px">🧬 <b>${genLabel(PET.generation)}</b>${PET.trainEpsPct === 20 ? ' · <span title="Inherited instincts: trains gently, guessing on only 20% of its moves, since a full reset would erase what it was born knowing.">trains on the cooled schedule</span>' : ''}</div>`;
  $('petHint').innerHTML = lineageNote + hint;
  $('bytesVal').textContent = PET.bytes;
  $('trophyVal').textContent = PROG ? PROG.trophies.reduce((a, b) => a + b, 0) : 0;
  $('muteBtn').textContent = muted ? '🔇' : '🔊';
}

// ------------------------------------------------------------ league
function tierUnlocked(i) { return i === 0 || (PROG.trophies[i - 1] || 0) >= 1; }
function renderLeague() {
  const gWrap = $('tierGrid');
  gWrap.innerHTML = '';
  let g_card;
  const g2 = gWrap;
  // Retired-to-stud pets keep venue ACCESS as fun exhibitions but are inert:
  // no BYTES earnings and a frozen brain. League tiers are barred outright
  // (the on-chain race() reverts for retired pets).
  const retired = !!(PET && PET.health === 4);
  const exhibitionNote = `<div class="rec" style="color:var(--amber);margin-top:4px">🎪 <b>Exhibition</b>: retired to stud, so no earnings and a frozen brain. Run it for the show.</div>`;
  if ((PROG.trophies[4] || 0) >= 1) gWrap.appendChild(el(`<div class="champ">👑 MAZE MASTER: ${esc(PET.name)} has conquered the Labyrinth 👑</div>`));
  // The Ghost: a single global brain that trains on every training race any
  // player runs, so it improves while the world plays. One battle per day —
  // unbounded challenges at a 1.8x payout are an expected-value money printer.
  const g = GHOST || { races: 0, wins: 0, losses: 0, fought: false, claimed: false };
  g_card = el(`<div class="card ghostCard">
    <div style="display:flex;align-items:center;gap:12px">
      <div class="medal" style="width:54px;height:54px;border-radius:14px;display:grid;place-items:center;font-size:26px;background:var(--card2);border:1px solid var(--line)">👻</div>
      <div style="flex:1">
        <h3 style="font-size:16px;letter-spacing:.5px">The Ghost <span style="color:var(--ink-dim);font-weight:600;font-size:11.5px">· evolving pack</span></h3>
        <div class="rec">A pack of 4 brains that learns from <b>every</b> practice run anyone takes${PACK_INFO ? ` · <b>Gen ${PACK_INFO.generation}</b>, ${PACK_INFO.total} runs absorbed` : ` · <b>${g.races}</b> races learned`}.
        You fight the reigning <b>champion</b>. Your record: <b>${g.wins}W / ${g.losses}L</b></div>
        ${retired ? exhibitionNote : ''}
      </div>
      <button class="btn ${retired ? 'ghost' : 'amber'} small" id="ghostBtn">${retired ? '🎪 Exhibition' : `👻 Challenge${GHOST_MULT ? ` · ${(GHOST_MULT/100).toFixed(2)}×` : ''}`}</button>
    </div>
  </div>`);
  g.el = g_card;
  gWrap.appendChild(g_card);

  const dailyCard = el(`<div class="card ghostCard">
    <div style="display:flex;align-items:center;gap:12px">
      <div class="medal" style="width:54px;height:54px;border-radius:14px;display:grid;place-items:center;font-size:26px;background:var(--card2);border:1px solid var(--line)">📅</div>
      <div style="flex:1">
        <h3 style="font-size:16px;letter-spacing:.5px">Daily Maze</h3>
        <div class="rec">A fresh maze generated on-chain, same for everyone, once a day.
        Finish it for <b>40 BYTES</b>, beat the Ghost on it for <b>double</b>. Win or lose, your League progress is never touched.</div>
        ${retired ? exhibitionNote : ''}
      </div>
      <button class="btn ${retired ? 'ghost' : (g.claimed ? 'ghost' : 'cyan')} small" id="dailyBtn" ${(g.claimed && !retired) ? 'disabled' : ''}>
        ${retired ? '🎪 Run for fun' : (g.claimed ? 'Run today' : '📅 Run daily')}</button>
    </div>
  </div>`);
  gWrap.appendChild(dailyCard);

  TIERS.forEach((t, i) => {
    const meta = TIER_META[i];
    const unlocked = tierUnlocked(i);
    const track = TRACKS[i];
    const tro = PROG.trophies[i] || 0;
    const best = PROG.bestSteps[i];
    const row = el(`<div class="card tier ${unlocked ? '' : 'locked'}">
      <div class="medal">${meta.icon}</div>
      <div>
        <h3>${meta.name} ${tro ? `<span class="troph">🏆×${tro}</span>` : ''}</h3>
        <div class="sub">${meta.blurb}<br>
          ${track.w}×${track.h} maze · par ${track.fastest} steps · entry <b>${t.entry ? t.entry + '🪙' : 'free'}</b> · 1st pays <b>${t.purse[0]}🪙</b>
          ${best ? ` · your best: <b>${best} steps</b>` : ''}</div>
      </div>
      <div class="right">
        ${retired ? `<div class="sub" title="Retired to stud: barred from league, wagers and tournaments. Its bloodline races on.">🐎 retired</div>`
                  : unlocked ? `<button class="btn mint small" data-race="${i}">🏎 RACE</button>`
                   : `<div class="sub">🔒 Win ${TIER_META[i - 1].name}</div>`}
      </div>
    </div>`);
    gWrap.appendChild(row);
  });
  gWrap.querySelectorAll('[data-race]').forEach(b => b.onclick = () => confirmRace(+b.dataset.race));
  const gb = $('ghostBtn'); if (gb) gb.onclick = confirmGhost;
  const db = $('dailyBtn'); if (db && !db.disabled) db.onclick = showDailyModal;
}

// Live mirror of PocketGP._epsWithConditions: the race epsilon actually used,
// = mood-nerves + today's weather − whatever items are spent. Weather is zeroed
// by a Tread; a Tonic shaves 3 off the total (floored to 0), both clamped to 25.
// `own*` gate the effect exactly like the contract's `> 0` checks, so a toggle
// with nothing owned changes nothing.
function racePreviewEps(useTonic, useTread) {
  const base = PET.raceEpsPct;                 // _raceEpsPct: mood × focus (cap 20)
  let w = PET.weather || 0;
  const treadOn = useTread && (PET.treads || 0) > 0;
  const tonicOn = useTonic && (PET.tonics || 0) > 0;
  if (treadOn) w = 0;
  let eps = base + w;
  if (tonicOn) eps = eps > 3 ? eps - 3 : 0;
  return Math.min(25, eps);
}

function confirmRace(i) {
  SND.click();
  const t = TIERS[i], meta = TIER_META[i];
  if (PET.bytes < t.entry) { toast(`Need ${t.entry}🪙 for the entry fee.`); return; }
  const bp = brainSummary(BRAIN);
  const m = moodNow();
  const w = PET.weather || 0;
  const wi = weatherInfo(w);
  const hungry = m <= 2;
  const haveTonic = (PET.tonics || 0) > 0;
  const haveTread = (PET.treads || 0) > 0;
  const calm = w === 0;

  // Pre-race checklist. FEED FIRST leads when hungry — it is the free implicit
  // item (+4 race-eps back), worth more than a Tonic and it costs no BYTES burn.
  const feedRow = hungry
    ? `<div class="rewardLine" style="background:rgba(255,201,77,.08);border-radius:8px;padding:8px 10px;align-items:center">
         <span>🍩 <b>Feed first. Free, and worth more than a Tonic.</b><br>
         <span class="sub" style="margin:0">${esc(PET.name)} is ${MOOD_INFO[m].key}; a snack drops race-nerves before you spend anything.</span></span>
         <button class="btn amber small" id="mFeed" ${PET.bytes < SNACK_PRICE[PET.upgrades[0]] ? 'disabled' : ''}>🍩 Feed (${SNACK_PRICE[PET.upgrades[0]]}🪙)</button>
       </div>` : '';

  // Item toggles — ladder races only. Tread is disabled+greyed on a calm day or
  // when none are owned; Tonic is disabled when none are owned.
  const tonicRow = `<label class="rewardLine" style="cursor:${haveTonic ? 'pointer' : 'not-allowed'};align-items:center;${haveTonic ? '' : 'opacity:.5'}">
      <span><input type="checkbox" id="useTonic" ${haveTonic ? '' : 'disabled'} style="width:17px;height:17px;vertical-align:-3px;accent-color:var(--cyan);margin-right:8px">
      🧪 <b>Tonic</b> · −3 nerves</span><b>own ${PET.tonics || 0}</b></label>`;
  const treadDisabled = calm || !haveTread;
  const treadWhy = calm ? 'calm skies, nothing to cancel' : (!haveTread ? 'none owned' : `cancels ${wi.name}`);
  const treadRow = `<label class="rewardLine" style="cursor:${treadDisabled ? 'not-allowed' : 'pointer'};align-items:center;${treadDisabled ? 'opacity:.5' : ''}">
      <span><input type="checkbox" id="useTread" ${treadDisabled ? 'disabled' : ''} style="width:17px;height:17px;vertical-align:-3px;accent-color:var(--cyan);margin-right:8px">
      👟 <b>Tread</b> · ${treadWhy}</span><b>own ${PET.treads || 0}</b></label>`;

  showModal(`
    <h2>${meta.icon} ${meta.name}</h2>
    <div class="sub">Hands off the wheel: ${esc(PET.name)} drives with what it has learned
    (${bp.statesSeen} situations memorized, ${bp.avgConfidence}% sure of its moves). Mood: <b>${MOOD_INFO[m].key}</b>.
    Today's weather: <b>${wi.chip}</b>.</div>
    <div style="margin-top:14px">
      ${meta.rivals.map(r => `<div class="rewardLine"><span><span style="display:inline-block;width:11px;height:11px;border-radius:4px;background:${r.color};margin-right:7px"></span>${r.name}</span><b>rival</b></div>`).join('')}
      <div class="rewardLine"><span>Entry fee</span><b>${t.entry ? '−' + t.entry + ' 🪙' : 'free'}</b></div>
      <div class="rewardLine"><span>Winner's purse</span><b>+${t.purse[0]} 🪙</b></div>
    </div>
    <div class="sub" style="margin-top:14px;font-weight:800;letter-spacing:.4px;text-transform:uppercase;font-size:10.5px;color:var(--ink-dim)">Pre-race checklist</div>
    <div style="margin-top:6px;display:grid;gap:6px">
      ${feedRow}
      ${tonicRow}
      ${treadRow}
      <div class="rewardLine" style="border-top:1px solid var(--line);margin-top:2px;padding-top:8px">
        <span>Race nerves <span title="How often your runner ignores what it learned and guesses at a turn. Lower is better: feeding, Tonics and Treads all push it down." style="cursor:help;opacity:.55">ⓘ</span></span><b id="epsLine">${racePreviewEps(false, false)}%</b></div>
    </div>
    <div class="modalBtns">
      <button class="btn ghost" id="mCancel">Back</button>
      <button class="btn mint" id="mGo">Start engines</button>
    </div>`);
  $('mCancel').onclick = () => { SND.click(); closeModal(); };

  const uT = $('useTonic'), uD = $('useTread');
  const relEps = () => {
    const t2 = uT && uT.checked, d2 = uD && uD.checked;
    const eps = racePreviewEps(t2, d2);
    // Show the working: base mood, + weather (or crossed out by a Tread), − Tonic.
    const parts = [`mood ${PET.raceEpsPct}`];
    if (d2 && haveTread) parts.push(`weather <s>+${w}</s>→0`);
    else if (w > 0) parts.push(`+${w} weather`);
    if (t2 && haveTonic) parts.push(`−3 tonic`);
    $('epsLine').innerHTML = `${eps}% <span class="sub" style="margin:0;font-weight:600">(${parts.join(' · ')})</span>`;
  };
  if (uT) uT.onchange = () => { SND.click(); relEps(); };
  if (uD) uD.onchange = () => { SND.click(); relEps(); };
  relEps();

  const mf = $('mFeed');
  if (mf) mf.onclick = async () => {
    try {
      await sendTx('feed', SEL.feed, ['uint256'], [SELECTED]);
      await refreshPet(); feedBurst = 1; SND.feed();
      toast(`${esc(PET.name)} munches happily! 🍩`);
      closeModal(); confirmRace(i);   // reopen with fresh mood + eps
    } catch (e) {}
  };

  $('mGo').onclick = async () => {
    const useTonic = !!(uT && uT.checked && haveTonic);
    const useTread = !!(uD && uD.checked && haveTread);
    closeModal();
    toast('📡 Race heading on-chain…', 1500);
    try {
      const balBefore = PET.bytes;
      if (useTonic || useTread) {
        await sendTx('raceWithItems', SEL.raceWithItems,
          ['uint256', 'uint8', 'uint32', 'bool', 'bool'], [SELECTED, i, rnd32(), useTonic, useTread]);
      } else {
        await sendTx('race', SEL.race, ['uint256', 'uint8', 'uint32'], [SELECTED, i, rnd32()]);
      }
      const lr = await chGetLastRace();
      await refreshPet();
      await refreshBrain(); // e.g. training done from another client
      await refreshBoards();
      const spent = [useTonic ? '🧪 Tonic' : null, useTread ? '👟 Tread' : null].filter(Boolean);
      if (spent.length) toast(`${spent.join(' + ')} spent. Good for this race only.`, 2600);
      playReplay(lr, i, { balBefore });
    } catch (e) { /* toast shown */ }
  };
}

// ------------------------------------------------------------ builder
// Tile byte encoding must match TrackManager: bit0 wall, bit1 goo, bit2 finish,
// bit3 start, high nibble = speed (3 = boost pad).
// Tile bytes match TrackManager/QRaceEngine. High nibble = speed: 1 (0x10) is
// plain road, 0 (0x00) is PAINT (road physics, but a DISTINCT observation —
// D12 flag 6), >=3 is a boost pad. Paint is the direction-parity accent that
// makes symmetric multi-start geometry learnable (see track-authoring-rules.md
// H1); it only disambiguates when it CONTRASTS with plain road, so the palette
// offers both.
const T_ROAD = 0x10, T_PAINT = 0x00, T_WALL = 1, T_GOO = 2, T_FINISH = 4, T_START = 8, T_BOOST = 0x30;
const TOOLS = [
  { v: T_ROAD,   name: 'Road',   c: '#101a3a' },
  { v: T_PAINT,  name: 'Paint',  c: '#3a2b6a' },
  { v: T_WALL,   name: 'Wall',   c: '#232e5c' },
  { v: T_GOO,    name: 'Goo',    c: '#b48bff' },
  { v: T_BOOST,  name: 'Boost',  c: '#59d5ff' },
  { v: T_START,  name: 'Start',  c: '#4ef0b2' },
  { v: T_FINISH, name: 'Finish', c: '#e8ecf8' },
];
let BUILD = null;   // { w, h, tiles: Uint8Array, tool, verdict }
let BUILD_HL = null;   // Set<cellIndex> highlighted by hovering a rule flag
let WS = { rows: [], sort: 'attempts', desc: true, minAttempts: 0, minFinishers: 0, minRate: 0 };

function newBuild(w = 11, h = 11) {
  const tiles = new Uint8Array(w * h);
  for (let y = 0; y < h; y++) for (let x = 0; x < w; x++) {
    tiles[y * w + x] = (x === 0 || y === 0 || x === w - 1 || y === h - 1) ? T_WALL : T_ROAD;
  }
  // A clean template that passes every hard rule out of the box: one start
  // bottom-left, one single-approach finish top-right (par-16 diagonal). Add
  // more starts with the Start tool — the rules rail will hold you to keeping
  // them equidistant.
  tiles[(h - 2) * w + 1] = T_START;
  tiles[1 * w + (w - 2)] = T_FINISH;
  tiles[2 * w + (w - 2)] = T_WALL;   // wall the lower approach → single-width finish
  return { w, h, tiles, tool: T_WALL, verdict: null };
}

/// ---- Track-authoring rules engine -----------------------------------------
/// Renders the measured design laws from research/track-authoring-rules.md as
/// LIVE pass/warn/fail flags as the author paints. HARD rules gate Publish
/// (red ✗ disables it); ADVISORY rules never block (amber ●). Pure functions of
/// the painted grid, re-run on every stroke — grids are <=225 cells so no
/// debounce is needed.
///
/// ON-CHAIN ALIAS GATE MIRROR. aliasStateHash / aliasCapOf / the conflict loop
/// below mirror src/MazeGen.sol `Learnability.{stateHash,aliasCap,aliasPct}` as
/// it stands on this branch (the parallel-session fix HAS landed):
///   - paint-aware hashing (paint byte 0x00 -> flag 6, distinct from road);
///   - the looser 40% cap for tracks carrying BOTH a road byte (0x10) AND a
///     paint byte (0x00), else the strict 25% cap;
///   - the ACTION-CONFLICT predicate: two cells only alias when they share a
///     state hash AND their optimal-move SETS are disjoint (no single move is
///     right at both). Recording all equally-optimal moves (not one arbitrary
///     "best") is what stops near-equal forks reading as conflicts.
/// If the on-chain gate ever changes, THIS MUST CHANGE WITH IT.
const AR_DIRS = [[0, -1], [0, 1], [-1, 0], [1, 0]];

// Exactly MazeGen.stateHash at speed 1 (flags Wall=0 Sticky=1 Boost[spd>=3]=2
// Finish=3 Paint[nibble==0]=6 Normal=4). Works on raw bytes so it matches the
// engine's real observation — the display stateHashJS omits the paint flag.
function aliasStateHash(tiles, w, h, x, y) {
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
// MazeGen.aliasCap: 40 only when the track carries both plain road (0x10) and
// paint (0x00) — paint only earns the looser bar when it CONTRASTS with road.
function aliasCapOf(tiles) {
  let hasRoad = false, hasPaint = false;
  for (let i = 0; i < tiles.length; i++) {
    if (tiles[i] === 0x10) hasRoad = true;
    else if (tiles[i] === 0x00) hasPaint = true;
  }
  return (hasRoad && hasPaint) ? 40 : 25;
}

/// Shared analysis: one BFS from the finishes plus the derived structures every
/// rule reads (per-cell distance, per-cell optimal-move mask, the racing-line
/// set, and the alias score). Mirrors TrackManager's BFS.
function analyzeBuild(b) {
  const { w, h, tiles } = b;
  const n = w * h;
  const dist = new Array(n).fill(Infinity);
  const q = [];
  const starts = [], finishes = [];
  for (let i = 0; i < n; i++) {
    if (tiles[i] & T_FINISH) { dist[i] = 0; q.push(i); finishes.push(i); }
    if (tiles[i] & T_START) starts.push(i);
  }
  for (let qi = 0; qi < q.length; qi++) {
    const cur = q[qi], cx = cur % w, cy = (cur / w) | 0;
    for (const [dx, dy] of AR_DIRS) {
      const nx = cx + dx, ny = cy + dy;
      if (nx < 0 || ny < 0 || nx >= w || ny >= h) continue;
      const ni = ny * w + nx;
      if ((tiles[ni] & T_WALL) || dist[ni] !== Infinity) continue;
      dist[ni] = dist[cur] + 1;
      q.push(ni);
    }
  }
  let par = Infinity;
  for (const s of starts) if (dist[s] < par) par = dist[s];

  // optimal-move mask: every direction that STRICTLY decreases BFS distance
  const optMask = new Array(n).fill(0);
  const hasProg = new Array(n).fill(false);
  for (let i = 0; i < n; i++) {
    if ((tiles[i] & T_WALL) || (tiles[i] & T_FINISH) || dist[i] === Infinity) continue;
    const cx = i % w, cy = (i / w) | 0;
    let bd = dist[i];
    for (const [dx, dy] of AR_DIRS) {
      const nx = cx + dx, ny = cy + dy;
      if (nx < 0 || ny < 0 || nx >= w || ny >= h) continue;
      const ni = ny * w + nx;
      if (tiles[ni] & T_WALL) continue;
      if (dist[ni] < bd) bd = dist[ni];
    }
    if (bd >= dist[i]) continue;             // dead cell (no progress move)
    let mask = 0;
    for (let k = 0; k < 4; k++) {
      const nx = cx + AR_DIRS[k][0], ny = cy + AR_DIRS[k][1];
      if (nx < 0 || ny < 0 || nx >= w || ny >= h) continue;
      const ni = ny * w + nx;
      if (tiles[ni] & T_WALL) continue;
      if (dist[ni] === bd) mask |= (1 << k);
    }
    optMask[i] = mask; hasProg[i] = true;
  }

  // alias: same observation hash + DISJOINT optimal-move sets -> unlearnable
  const idxs = [], hashes = [];
  for (let i = 0; i < n; i++) if (hasProg[i]) { idxs.push(i); hashes.push(aliasStateHash(tiles, w, h, i % w, (i / w) | 0)); }
  const m = idxs.length;
  const conflictCells = new Set();
  let conflicted = 0;
  for (let i = 0; i < m; i++) {
    for (let j = 0; j < m; j++) {
      if (i === j) continue;
      if (hashes[i] === hashes[j] && (optMask[idxs[i]] & optMask[idxs[j]]) === 0) { conflicted++; conflictCells.add(idxs[i]); break; }
    }
  }
  const alias = m ? Math.round(conflicted * 100 / m) : 100;
  const cap = aliasCapOf(tiles);

  // racing line: every cell reachable forward from a start along optimal moves
  const line = new Set();
  const stack = [];
  for (const s of starts) if (dist[s] !== Infinity) { line.add(s); stack.push(s); }
  while (stack.length) {
    const cur = stack.pop(), cx = cur % w, cy = (cur / w) | 0;
    for (let k = 0; k < 4; k++) {
      if (!(optMask[cur] & (1 << k))) continue;
      const ni = (cy + AR_DIRS[k][1]) * w + (cx + AR_DIRS[k][0]);
      if (!line.has(ni)) { line.add(ni); stack.push(ni); }
    }
  }
  return { w, h, tiles, n, dist, starts, finishes, par, optMask, hasProg, alias, cap, conflictCells, line };
}

/// The measured ruleset as flags. `group`: 'gate' (fairness, hard) or 'fun'
/// (advisory). `level`: pass | warn | fail. Only 'fail' blocks Publish.
function evaluateRules(a) {
  const { w, h, tiles, dist, starts, finishes, par, optMask, alias, cap, conflictCells, line } = a;
  const flags = [];
  const F = (o) => flags.push(o);

  // H5 — solvable & every start reaches a finish (chain-enforced; a real revert)
  if (!finishes.length) F({ id: 'H5', group: 'gate', level: 'fail', label: 'Reachable', message: 'No finish tile. Paint a checkered finish.' });
  else if (!starts.length) F({ id: 'H5', group: 'gate', level: 'fail', label: 'Reachable', message: 'No start tile. Paint at least one start.' });
  else {
    const unreach = starts.filter(s => dist[s] === Infinity);
    if (unreach.length) F({ id: 'H5', group: 'gate', level: 'fail', label: 'Reachable', message: `${unreach.length} start${unreach.length > 1 ? 's' : ''} can't reach a finish, so publishing is blocked.`, cells: unreach });
    else F({ id: 'H5', group: 'gate', level: 'pass', label: 'Reachable', message: 'Every start reaches a finish.' });
  }
  const solvable = finishes.length && starts.length && par !== Infinity;

  // H6 — par 8..24 (protects the author's daily publish slot)
  if (solvable) {
    if (par < 8) F({ id: 'H6', group: 'gate', level: 'fail', label: 'Par 8-24', message: `Par ${par} is too short: the race ends before skill can show. Spread start and finish apart.` });
    else if (par > 24) F({ id: 'H6', group: 'gate', level: 'fail', label: 'Par 8-24', message: `Par ${par} is too long. Races cap at 100 moves, and past about a third of that pets time out instead of learning.` });
    else F({ id: 'H6', group: 'gate', level: 'pass', label: 'Par 8-24', message: `Par ${par} steps, inside the learnable band.` });
  }

  // H2 — multi-start fields must be equidistant (unequal starts INVERT skill)
  if (starts.length >= 2 && solvable) {
    const off = starts.filter(s => dist[s] !== par);
    if (off.length) F({ id: 'H2', group: 'gate', level: 'fail', label: 'Equidistant starts', message: `Starts sit at unequal distances (par ${par}, off by up to ${Math.max(...off.map(s => dist[s])) - par}). Unequal starts INVERT skill: the near lane wins regardless. Make every start exactly par.`, cells: off });
    else F({ id: 'H2', group: 'gate', level: 'pass', label: 'Equidistant starts', message: `All ${starts.length} starts are exactly par. A fair grid.` });
  }
  if (starts.length && ![1, 2, 4].includes(starts.length))
    F({ id: 'H2b', group: 'gate', level: 'warn', label: 'Start count', message: `${starts.length} starts, but venues field 1, 2 or 4 cars. Starts beyond the field size never get trained.` });

  // H1 — direction-parity / learnability (heuristic; THE on-chain publish gate)
  if (solvable) {
    if (alias > cap) F({ id: 'H1', group: 'gate', level: 'fail', label: 'Learnable', heuristic: true, message: `${alias}% of corners look identical but demand opposite moves (cap ${cap}%). Pets can't tell them apart, so publishing is blocked.`, hint: 'Break the symmetry, or Paint the leftward/upward corridors and leave rightward/downward as plain Road so each direction owns its look.', cells: [...conflictCells] });
    else F({ id: 'H1', group: 'gate', level: 'pass', label: 'Learnable', heuristic: true, message: `${alias}% conflicting corners (cap ${cap}%). Pets can learn it.` });
  }

  if (!solvable) return flags;

  // ---- Advisory / fun levers (never block) ---------------------------------
  // S1 / H3 — texture-distinct near-equal ALTERNATE lines (the #1 fun lever)
  const forks = [...line].filter(i => optMask[i] && (optMask[i] & (optMask[i] - 1)) !== 0);
  if (!forks.length)
    F({ id: 'S1', group: 'fun', level: 'warn', label: 'Alternate lines', message: 'One racing line: every clean run ties, so wins come down to a coin flip.', hint: 'Add a near-equal alternate line (1 or 2 steps longer at most) textured differently (Paint / a Boost / Goo). The #1 fun lever.' });
  else
    F({ id: 'S1', group: 'fun', level: 'pass', label: 'Alternate lines', message: `${forks.length} branch point${forks.length > 1 ? 's' : ''}. Navigation quality can show up as finishing time.`, cells: forks });

  // S2 — boost pads belong ON the racing line
  const boosts = [];
  for (let i = 0; i < a.n; i++) if (!(tiles[i] & T_WALL) && (tiles[i] >> 4) >= 3) boosts.push(i);
  if (boosts.length) {
    const off = boosts.filter(i => !line.has(i));
    if (off.length) F({ id: 'S2', group: 'fun', level: 'warn', label: 'Boost placement', message: `${off.length} boost pad${off.length > 1 ? 's' : ''} off the racing line: a wash. Pads reward speed only when they sit on the line.`, cells: off });
    else F({ id: 'S2', group: 'fun', level: 'pass', label: 'Boost placement', message: 'Boost pads sit on the racing line.', cells: boosts });
  }

  // S3 — goo is a fee, best BESIDE the line as free texture
  const goos = [];
  for (let i = 0; i < a.n; i++) if (tiles[i] & T_GOO) goos.push(i);
  if (goos.length) {
    const on = goos.filter(i => line.has(i));
    if (on.length) F({ id: 'S3', group: 'fun', level: 'warn', label: 'Goo placement', message: `${on.length} goo tile${on.length > 1 ? 's' : ''} on the racing line is a forced toll. Goo works best BESIDE the line as free texture.`, cells: on });
    else F({ id: 'S3', group: 'fun', level: 'pass', label: 'Goo placement', message: 'Goo sits beside the line: free texture.', cells: goos });
  }

  // S4 / H4 — terminal co-passage: one finish, single-width final approach
  const approaches = new Set();
  for (const f of finishes) {
    const cx = f % w, cy = (f / w) | 0;
    for (const [dx, dy] of AR_DIRS) {
      const nx = cx + dx, ny = cy + dy;
      if (nx < 0 || ny < 0 || nx >= w || ny >= h) continue;
      const ni = ny * w + nx;
      if (!(tiles[ni] & T_WALL) && line.has(ni) && dist[ni] === 1) approaches.add(ni);
    }
  }
  if (finishes.length > 1 || approaches.size > 1)
    F({ id: 'H4', group: 'fun', level: 'warn', label: 'Terminal contention', message: finishes.length > 1
      ? `${finishes.length} finish tiles: two cars can finish on the same beat, and the winner falls to a hidden coin flip. Keep ONE finish tile.`
      : `${approaches.size} parallel final approaches let cars co-finish (a hidden coin flip). Narrow the final tile to single-width; merge earlier.`,
      cells: finishes.concat([...approaches]) });
  else
    F({ id: 'H4', group: 'fun', level: 'pass', label: 'Terminal contention', message: 'Single-width finish: rivals must fight for the final tile instead of tying into a hidden coin flip.', cells: finishes });

  // S5 — width-1 is the default; widen only with distinct texture
  const wideCells = new Set();
  const openLane = (t) => !(t & T_WALL) && !(t & T_START) && !(t & T_FINISH);
  for (let y = 0; y < h - 1; y++) for (let x = 0; x < w - 1; x++) {
    const i0 = y * w + x, i1 = i0 + 1, i2 = i0 + w, i3 = i2 + 1;
    const t0 = tiles[i0];
    if (openLane(t0) && tiles[i1] === t0 && tiles[i2] === t0 && tiles[i3] === t0) { wideCells.add(i0); wideCells.add(i1); wideCells.add(i2); wideCells.add(i3); }
  }
  if (wideCells.size >= 12)   // a couple of stray 2x2 pockets are fine; a hall is not
    F({ id: 'S5', group: 'fun', level: 'warn', label: 'Corridor width', message: 'Wide same-texture lanes let cars run side-by-side and look identical to the brain, so it cannot tell the lanes apart. Paint one lane so each column owns its look.', cells: [...wideCells] });

  return flags;
}

/// Wraps the rules engine into the shape the builder UI reads. `ok` is gated on
/// the HARD rules only (fail-level); advisories never block Publish.
function validateBuild(b) {
  const a = analyzeBuild(b);
  const flags = evaluateRules(a);
  const fails = flags.filter(f => f.level === 'fail');
  return {
    ok: fails.length === 0, alias: a.alias, cap: a.cap, par: a.par,
    starts: a.starts.length, flags,
    why: fails.length ? fails.map(f => f.message).join('  ') : null,
  };
}

const PUBLISH_HINT_OK = 'Publishing costs no BYTES. This layout clears every fairness gate, the same bar the daily maze holds itself to.';
const PUBLISH_HINT_BAD = 'Fix the red ✗ flags to publish. They gate the button so an unfair or unlearnable track never burns your daily slot. Amber ● flags are advice, not blocks.';

function flagIco(level) { return level === 'pass' ? '✓' : level === 'warn' ? '●' : '✗'; }

/// Paints the flag rail beside the canvas. Hovering a flag with cells lights
/// them up on the builder canvas (drawBuild reads BUILD_HL).
function renderFlagRail(flags) {
  const rail = $('flagRail');
  if (!rail) return;
  const item = (f, i) => `<div class="flag ${f.level} ${f.cells && f.cells.length ? 'hl' : ''}" data-fi="${i}">
      <span class="ico">${flagIco(f.level)}</span>
      <span class="body"><span class="lbl">${esc(f.label)}${f.heuristic ? ' <span class="heur">(estimate)</span>' : ''}</span><span class="msg">: ${esc(f.message)}</span>${f.hint && f.level !== 'pass' ? `<span class="hintline">↳ ${esc(f.hint)}</span>` : ''}</span></div>`;
  const gate = flags.filter(f => f.group === 'gate');
  const fun = flags.filter(f => f.group === 'fun');
  let html = '';
  if (gate.length) html += `<div class="flagHdr">Fairness gate</div>` + gate.map(f => item(f, flags.indexOf(f))).join('');
  if (fun.length) html += `<div class="flagHdr">Fun levers</div>` + fun.map(f => item(f, flags.indexOf(f))).join('');
  rail.innerHTML = html;
  rail.querySelectorAll('.flag.hl').forEach(el2 => {
    const f = flags[+el2.dataset.fi];
    const on = () => { BUILD_HL = new Set(f.cells); drawBuild(); };
    const off = () => { BUILD_HL = null; drawBuild(); };
    el2.onmouseenter = on; el2.onmouseleave = off; el2.onclick = on;
  });
}

function renderBuild() {
  const p = $('buildPanel');
  if (!p) return;
  if (!BUILD) BUILD = newBuild();
  const b = BUILD;
  b.verdict = validateBuild(b);
  const v = b.verdict;
  p.innerHTML = `
    <div id="buildWrap">
      <div class="card" style="padding:14px">
        <div class="tools">
          ${TOOLS.map(t => `<button class="tool ${b.tool === t.v ? 'on' : ''}" data-tool="${t.v}">
            <span style="display:inline-block;width:10px;height:10px;border-radius:3px;background:${t.c};margin-right:6px"></span>${t.name}</button>`).join('')}
          <button class="tool" id="bClear">Clear</button>
          <button class="tool" id="bFill">Fill walls</button>
        </div>
        <div class="soonRow" title="${esc(RESERVED_SOON_NOTE)}">
          <span class="soonTag">COMING SOON</span>
          ${Object.keys(RESERVED_TINT).map(k => { const rt = RESERVED_TINT[k];
            return `<button class="tool soonChip" disabled aria-disabled="true" title="${esc(reservedTip(+k))}" style="--c:${rt.c}">${rt.label} ${rt.name}</button>`; }).join('')}
          <span class="soonNote">reserved tile classes · not placeable yet · they play as plain road</span>
        </div>
        <canvas id="buildCanvas"></canvas>
      </div>
      <div style="display:grid;gap:14px;align-content:start">
        <div class="card verdict">
          <div class="row"><span>Par</span><b>${v.par === undefined || v.par === Infinity ? '—' : v.par + ' steps'}</b></div>
          <div class="row"><span>Start tiles</span><b>${v.starts ?? 0}</b></div>
          <div class="row"><span>Look-alike corners</span><b class="${v.alias === undefined ? '' : v.alias <= v.cap ? 'ok' : 'bad'}">${v.alias === undefined ? '—' : v.alias + '% · cap ' + v.cap}</b></div>
          <div id="flagRail" class="flagRail"></div>
          <input type="text" id="bName" maxlength="20" placeholder="Track name…" style="margin-top:6px">
          <button class="btn mint small" id="bPublish" ${v.ok ? '' : 'disabled'} style="width:100%;margin-top:8px">
            📤 Publish (free)</button>
          <div class="hint" id="bPublishHint" style="margin-top:8px">${v.ok ? PUBLISH_HINT_OK : PUBLISH_HINT_BAD}</div>
        </div>
      </div>
    </div>
    <div class="sectionTitle">Community circuits</div>
    <div class="card" style="padding:14px">
      <div class="filters">
        <span>Filter:</span>
        <label>min attempts <input type="number" id="fAtt" value="${WS.minAttempts}" min="0"></label>
        <label>min finishers <input type="number" id="fFin" value="${WS.minFinishers}" min="0"></label>
        <label>min finish rate % <input type="number" id="fRate" value="${WS.minRate}" min="0" max="100"></label>
        <button class="tool" id="fReset">reset</button>
      </div>
      <div id="wsChart"></div>
      <div class="hint" style="margin-top:8px">Racing a community circuit costs <b>2 BYTES</b> · 1 is burned, 1 goes to the track's author.</div>
    </div>`;
  p.querySelectorAll('[data-tool]').forEach(el2 => el2.onclick = () => { b.tool = +el2.dataset.tool; renderBuild(); });
  $('bClear').onclick = () => { BUILD = newBuild(b.w, b.h); renderBuild(); };
  $('bFill').onclick = () => {
    for (let y = 1; y < b.h - 1; y++) for (let x = 1; x < b.w - 1; x++) b.tiles[y * b.w + x] = T_WALL;
    renderBuild();
  };
  $('bPublish').onclick = publishBuild;
  ['fAtt','fFin','fRate'].forEach((id, i) => $(id).oninput = () => {
    WS.minAttempts = +$('fAtt').value || 0;
    WS.minFinishers = +$('fFin').value || 0;
    WS.minRate = +$('fRate').value || 0;
    renderChart();
  });
  $('fReset').onclick = () => { WS.minAttempts = WS.minFinishers = WS.minRate = 0; renderBuild(); };
  wireBuildCanvas();
  drawBuild();
  renderFlagRail(v.flags);
  renderChart();
}

function wireBuildCanvas() {
  const cv = $('buildCanvas');
  const b = BUILD;
  const ts = Math.max(18, Math.min(Math.floor(720 / b.w), 38));
  cv.width = b.w * ts; cv.height = b.h * ts; cv.dataset.ts = ts;
  let painting = false;
  const paint = (ev) => {
    const r = cv.getBoundingClientRect();
    const x = Math.floor((ev.clientX - r.left) / r.width * b.w);
    const y = Math.floor((ev.clientY - r.top) / r.height * b.h);
    if (x < 0 || y < 0 || x >= b.w || y >= b.h) return;
    if (x === 0 || y === 0 || x === b.w - 1 || y === b.h - 1) return;  // keep the border
    if (b.tiles[y * b.w + x] === b.tool) return;
    b.tiles[y * b.w + x] = b.tool;
    b.verdict = validateBuild(b);
    drawBuild();
    updateVerdict();
  };
  cv.onpointerdown = (e) => { painting = true; cv.setPointerCapture(e.pointerId); paint(e); };
  cv.onpointermove = (e) => { if (painting) paint(e); };
  cv.onpointerup = () => { painting = false; };
}

function updateVerdict() {
  const v = BUILD.verdict;
  const box = document.querySelector('.verdict');
  if (!box) return;
  const rows = box.querySelectorAll('.row b');
  if (rows[0]) rows[0].textContent = (v.par === undefined || v.par === Infinity) ? '—' : v.par + ' steps';
  if (rows[1]) rows[1].textContent = v.starts ?? 0;
  if (rows[2]) { rows[2].textContent = v.alias === undefined ? '—' : v.alias + '% · cap ' + v.cap; rows[2].className = v.alias === undefined ? '' : v.alias <= v.cap ? 'ok' : 'bad'; }
  renderFlagRail(v.flags);
  const pb = $('bPublish'); if (pb) pb.disabled = !v.ok;
  const hint = $('bPublishHint'); if (hint) hint.innerHTML = v.ok ? PUBLISH_HINT_OK : PUBLISH_HINT_BAD;
}

function drawBuild() {
  const cv = $('buildCanvas'); if (!cv || !BUILD) return;
  const ctx = cv.getContext('2d');
  const b = BUILD, ts = +cv.dataset.ts;
  ctx.clearRect(0, 0, cv.width, cv.height);
  for (let y = 0; y < b.h; y++) for (let x = 0; x < b.w; x++) {
    const t = b.tiles[y * b.w + x], px = x * ts, py = y * ts;
    if (t & T_WALL) { ctx.fillStyle = '#232e5c'; ctx.fillRect(px, py, ts, ts);
      ctx.fillStyle = '#2c3a70'; ctx.fillRect(px + 2, py + 2, ts - 4, ts - 8); continue; }
    ctx.fillStyle = (x + y) % 2 ? '#0e1633' : '#101a3a';
    ctx.fillRect(px, py, ts, ts);
    if (t === T_PAINT) {   // direction-parity accent — a distinct observation, road physics
      ctx.save(); ctx.beginPath(); ctx.rect(px, py, ts, ts); ctx.clip();
      ctx.fillStyle = 'rgba(180,139,255,.10)'; ctx.fillRect(px, py, ts, ts);
      ctx.strokeStyle = 'rgba(180,139,255,.45)'; ctx.lineWidth = 1.5;
      for (let o = -ts; o <= ts; o += 5) { ctx.beginPath(); ctx.moveTo(px + o, py); ctx.lineTo(px + o + ts, py + ts); ctx.stroke(); }
      ctx.restore();
    }
    if (t & T_START) { ctx.fillStyle = 'rgba(78,240,178,.18)'; ctx.fillRect(px, py, ts, ts);
      ctx.fillStyle = '#4ef0b2'; ctx.fillRect(px, py + ts - 4, ts, 3); }
    if (t & T_FINISH) { const s = ts / 4;
      for (let a = 0; a < 4; a++) for (let c = 0; c < 4; c++) {
        ctx.fillStyle = (a + c) % 2 ? '#e8ecf8' : '#11182f';
        ctx.fillRect(px + a * s, py + c * s, s, s); } }
    if (t & T_GOO) { ctx.fillStyle = 'rgba(180,139,255,.85)';
      ctx.beginPath(); ctx.ellipse(px + ts/2, py + ts/2, ts*0.32, ts*0.25, 0.4, 0, 7); ctx.fill(); }
    if ((t >> 4) > 1) { ctx.strokeStyle = '#59d5ff'; ctx.lineWidth = 2; ctx.lineCap = 'round';
      for (const off of [-0.14, 0.10]) { ctx.beginPath();
        ctx.moveTo(px + ts*(0.32+off), py + ts*0.33); ctx.lineTo(px + ts*(0.52+off), py + ts*0.5);
        ctx.lineTo(px + ts*(0.32+off), py + ts*0.67); ctx.stroke(); } }
    ctx.strokeStyle = 'rgba(42,55,104,.5)'; ctx.lineWidth = 1;
    ctx.strokeRect(px + 0.5, py + 0.5, ts - 1, ts - 1);
  }
  // rule-flag highlight overlay (set by hovering a flag in the rail)
  if (BUILD_HL && BUILD_HL.size) {
    for (const i of BUILD_HL) {
      const x = i % b.w, y = (i / b.w) | 0, px = x * ts, py = y * ts;
      ctx.fillStyle = 'rgba(255,224,102,.20)'; ctx.fillRect(px, py, ts, ts);
      ctx.strokeStyle = '#ffe066'; ctx.lineWidth = 3;
      ctx.strokeRect(px + 1.5, py + 1.5, ts - 3, ts - 3);
    }
  }
}

async function publishBuild() {
  const b = BUILD;
  if (!b.verdict.ok) return;
  const name = ($('bName').value || 'Untitled').slice(0, 20);
  const hex = Array.from(b.tiles).map(x => x.toString(16).padStart(2, '0')).join('');
  const nameHex = '0x' + Array.from(new TextEncoder().encode(name)).map(x => x.toString(16).padStart(2, '0')).join('');
  try {
    await sendTx('publish', SEL.wsPublish, ['uint8', 'uint8', 'bytes', 'bytes32'],
      [b.w, b.h, '0x' + hex, nameHex], WORKSHOP());
    SND.chime();
    toast(`📤 "${esc(name)}" published. Free, and it cleared every fairness gate.`);
    await refreshWorkshop();
    renderBuild();
  } catch (e) {}
}

async function refreshWorkshop() {
  try {
    const [n] = await RPC.call(WORKSHOP(), SEL.wsCount, [], [], ['uint']);
    if (!n) { WS.rows = []; return; }
    // page() now trails an 11th array `earned` (cumulative BYTES royalties paid
    // to the track author). Decode order: author, trackId, name, attempts,
    // finishes, racers, bestSteps, par, aliasPct, createdAt, earned.
    const r = await RPC.call(WORKSHOP(), SEL.wsPage, ['uint256', 'uint256'], [0, Math.min(n, 100)],
      ['address[]', 'uint256[]', 'uint256[]', 'uint32[]', 'uint32[]', 'uint32[]', 'uint16[]', 'uint16[]', 'uint32[]', 'uint32[]', 'uint256[]']);
    WS.rows = r[0].map((author, i) => ({
      author, idx: i, name: decodeName(r[2][i]),
      attempts: r[3][i], finishes: r[4][i], racers: r[5][i],
      best: r[6][i], par: r[7][i], alias: r[8][i], earned: (r[10] && r[10][i]) || 0,
    }));
  } catch (e) { WS.rows = []; }
}
function decodeName(v) {
  if (typeof v === 'string') return v;
  try {
    let hex = BigInt(v).toString(16).padStart(64, '0');
    let out = '';
    for (let i = 0; i < 64; i += 2) {
      const c = parseInt(hex.slice(i, i + 2), 16);
      if (c) out += String.fromCharCode(c);
    }
    return out || 'Untitled';
  } catch (e) { return 'Untitled'; }
}

const WS_COLS = [
  { k: 'name', t: 'Track', num: false },
  { k: 'attempts', t: 'Attempts' },
  { k: 'racers', t: 'Racers' },
  { k: 'finishes', t: 'Finishers' },
  { k: 'rate', t: 'Finish %' },
  { k: 'best', t: 'Best' },
  { k: 'par', t: 'Par' },
  { k: 'alias', t: 'Look-alike %' },
  { k: 'earned', t: '🪙 Earned' },
];
function renderChart() {
  const el2 = $('wsChart');
  if (!el2) return;
  let rows = WS.rows.map(r => ({ ...r, rate: r.attempts ? Math.round(r.finishes * 100 / r.attempts) : 0 }));
  rows = rows.filter(r => r.attempts >= WS.minAttempts && r.finishes >= WS.minFinishers && r.rate >= WS.minRate);
  rows.sort((a, b) => {
    const va = a[WS.sort], vb = b[WS.sort];
    const c = typeof va === 'string' ? String(va).localeCompare(String(vb)) : va - vb;
    return WS.desc ? -c : c;
  });
  if (!WS.rows.length) {
    el2.innerHTML = `<div class="hint">No community circuits yet. Build one above and publish it.</div>`;
    return;
  }
  el2.innerHTML = `<table class="chart"><thead><tr>
      ${WS_COLS.map(c => `<th data-col="${c.k}" class="${WS.sort === c.k ? 'sorted' : ''}">${c.t}${WS.sort === c.k ? (WS.desc ? ' ▾' : ' ▴') : ''}</th>`).join('')}
      <th></th></tr></thead><tbody>
      ${rows.map(r => `<tr>
        <td><b>${esc(r.name)}</b></td>
        <td>${r.attempts}</td><td>${r.racers}</td><td>${r.finishes}</td>
        <td>${r.attempts ? r.rate + '%' : '—'}</td>
        <td>${r.best || '—'}</td><td>${r.par}</td><td>${r.alias}%</td>
        <td>${r.earned || 0}🪙</td>
        <td><button class="btn mint small" data-ws="${r.idx}" title="2 BYTES · 1 goes to the author">🏎 Race</button></td>
      </tr>`).join('')}
      </tbody></table>
      ${rows.length === 0 ? '<div class="hint" style="margin-top:8px">No circuits match those filters.</div>' : ''}`;
  el2.querySelectorAll('th[data-col]').forEach(th => th.onclick = () => {
    const k = th.dataset.col;
    if (WS.sort === k) WS.desc = !WS.desc; else { WS.sort = k; WS.desc = true; }
    renderChart();
  });
  el2.querySelectorAll('[data-ws]').forEach(btn => btn.onclick = () => raceCommunity(+btn.dataset.ws));
}

async function raceCommunity(idx) {
  SND.click();
  try {
    await sendTx('wsRace', SEL.wsRace, ['uint256', 'uint256', 'uint32'], [idx, SELECTED, 0], WORKSHOP());
    const lr = await chGetLastRace();
    await refreshPet(); await refreshBrain(); await refreshWorkshop();
    const track = await chGetTrack(800 + idx);
    playReplay(lr, highestUnlocked(), { daily: true, track, community: true });
  } catch (e) {}
}

// ------------------------------------------------------------ boards
function renderBoards() {
  const p = $('boardsPanel');
  if (!p) return;
  const g = GHOST || { races: 0, wins: 0, losses: 0 };
  const short = (a) => (typeof a === 'string' && a.startsWith('0x'))
    ? (a.toLowerCase() === RPC.from.toLowerCase() ? esc(PET.name) : a.slice(0, 6) + '…' + a.slice(-4))
    : esc(a);
  const isYou = (a) => (typeof a === 'string' && a.startsWith('0x'))
    ? a.toLowerCase() === RPC.from.toLowerCase() : a === 'you';
  fetchBoardWraps();   // async; re-renders once when rivals' wraps arrive
  let html = bossCardHTML() + questBoardHTML() + `<div class="shopGrid">`;
  TIERS.forEach((t, i) => {
    const rows = (BOARDS[i] || []);
    html += `<div class="card board"><h4>${TIER_META[i].icon} ${TIER_META[i].name}
      <span style="color:var(--ink-dim);font-weight:600;font-size:11.5px">· par ${TRACKS[i].fastest}</span></h4>`;
    if (!rows.length) html += `<div class="rec" style="color:var(--ink-dim);font-size:12.5px">No times yet. Finish a race here.</div>`;
    rows.forEach((r, k) => {
      const canScout = !isYou(r.who) && typeof r.who === 'string' && r.who.startsWith('0x');
      const scoutBtn = canScout
        ? ` <button class="btn ghost small" style="padding:2px 8px;font-size:11px" data-scout="${r.who}" title="Read this brain & field it">🔭 Scout</button>` : '';
      html += `<div class="lbRow ${isYou(r.who) ? 'you' : ''}">
        <span class="pos">${['🥇','🥈','🥉'][k] || (k + 1)}</span>
        <span>${wrapChip(r.who)}${short(r.who)}</span><span class="t">${r.steps} steps${scoutBtn}</span></div>`;
    });
    html += `</div>`;
  });
  p.innerHTML = html + '</div>';
  p.querySelectorAll('[data-scout]').forEach(b => b.onclick = () => openScoutModal(b.dataset.scout));
  const mb = $('moltBtn'); if (mb) mb.onclick = doMolt;
}

// The evolving-boss card. The Ghost is a PACK of 4 brains (GhostPack.sol): it
// absorbs community training round-robin, and once a full cadence per member has
// been absorbed anyone may molt() — the members are race-evaluated, the weakest
// is culled, and its slot is re-bred (probation-tested) from the two best. You
// always fight the reigning CHAMPION. Falls back to the legacy one-brain record
// on a pre-pack deployment (or the plain demo without a pack wired).
function bossCardHTML() {
  const p = PACK_INFO;
  const g = GHOST || { races: 0, wins: 0, losses: 0 };
  if (!p) {
    return `<div class="card ghostCard" style="margin-bottom:14px">
      <h4>👻 The Ghost</h4>
      <div class="rec">The Ghost pack has learned from <b>${g.races}</b> practice runs.
      You: <b>${g.wins}W / ${g.losses}L</b> against the champion.</div>
    </div>`;
  }
  const CADENCE = 200;   // MOLT_CADENCE (50) × PACK_SIZE (4)
  const slots = p.ids.map((id, i) => {
    const champ = i === p.championSlot;
    const label = i === 0 ? 'Member 0 · legacy Ghost' : 'Member ' + i;
    return `<div class="bossSlot${champ ? ' champ' : ''}">
      <div class="bossSlotHd"><b>${label}</b>${champ ? '<span class="champTag">👑 CHAMPION</span>' : ''}</div>
      <div class="bossSlotStat">Last race-off <b>${Number(p.finishes[i])}/6</b> · <b>${Number(p.absorbed[i])}</b> runs absorbed</div>
    </div>`;
  }).join('');
  const pct = Math.min(100, Math.round(p.sinceMolt * 100 / CADENCE));
  const moltBtn = p.ready
    ? `<div class="rec" style="font-size:11.5px">Anyone may trigger the boss's evolution. The verdict is
         objective: a solo race-off culls the weakest brain and re-breeds it from the two best.</div>
       <button class="btn amber" id="moltBtn" style="width:100%">🧬 The pack is ready to molt</button>`
    : `<div class="bossMoltbar"><div class="bossMoltfill" style="width:${pct}%"></div></div>
       <div class="rec" style="font-size:11.5px">${p.sinceMolt}/${CADENCE} practice runs until the next molt.</div>`;
  return `<div class="card ghostCard bossCard" style="margin-bottom:14px">
    <div class="bossHd">
      <div class="medal bossMedal">🧬</div>
      <div style="flex:1">
        <h3 style="font-size:16px;letter-spacing:.4px">The Ghost · Generation ${p.generation}</h3>
        <div class="rec">The pack learns from <b>every</b> practice run anyone takes
        (<b>${p.total}</b> runs absorbed). You fight the reigning <b>champion</b>.
        Your record: <b>${g.wins}W / ${g.losses}L</b>.</div>
      </div>
    </div>
    <div class="bossSlots">${slots}</div>
    ${moltBtn}
  </div>`;
}

// Permissionless boss evolution. Anyone may molt once moltReady(); the eval is an
// objective solo race-off on the chosen track, so there is no discretion to game.
async function doMolt() {
  SND.click();
  toast('🧬 Pack race-off: culling the weakest brain…', 1800);
  try {
    await sendTx('molt', SEL.gpMolt, ['uint256'], [highestUnlocked()], PACK());
    await refreshBoards();
    renderBoards();
    const p = PACK_INFO;
    if (p) {
      SND.chime();
      const champ = p.championSlot === 0 ? 'the legacy Ghost' : 'Member ' + p.championSlot;
      toast(`🧬 The pack molted into Generation ${p.generation}. Champion: ${champ}.`, 3400);
    }
  } catch (e) { /* sendTx already toasts the revert reason */ }
}

// Scout drawer — brains are public, so this reads the car's on-chain brain and
// board times, then offers to FIELD it (you pay, split 70/30) in a duel or the
// tournament. Consent is scoutable(car); a non-training race never writes a
// Q-table, so fielding can never damage the scouted brain.
async function openScoutModal(addr) {
  SND.click();
  const shortAddr = addr.slice(0, 6) + '…' + addr.slice(-4);
  showModal(`<h2>🔭 Scouting ${shortAddr}…</h2><div class="sub">Reading the stable on-chain…</div>`);
  // The leaderboard rows are wallet addresses; pets are TOKENS. Enumerate the
  // wallet's stable and pick its best fieldable pet: the first token that is
  // HEALTHY (3) and scoutable. Falls back to its first pet for display.
  let stats = { statesSeen: 0, avgConfidence: 0, wallStates: 0 }, ok = false, name = null, health = 0;
  let scoutToken = 0;
  try {
    const theirs = await chTokensOwnedBy(addr);
    let firstPet = 0;
    for (const id of theirs) {
      if (!firstPet) firstPet = id;
      const h = await chTokenHealth(id);
      const sc = await chTokenScoutable(id);
      if (h === 3 && sc) { scoutToken = id; health = h; ok = true; break; }
      if (id === firstPet) { health = h; ok = sc; }
    }
    if (!scoutToken) scoutToken = firstPet;
  } catch (e) {}
  if (scoutToken) {
    try { stats = await chBrainStats(scoutToken); } catch (e) {}
    try { name = await chPetNameOfToken(scoutToken); } catch (e) {}
  }
  const times = [];
  BOARDS.forEach((rows, i) => {
    const hit = (rows || []).find(r => r.who && typeof r.who === 'string' && r.who.toLowerCase() === addr.toLowerCase());
    if (hit) times.push({ tier: i, steps: hit.steps });
  });
  const registering = ARENA && ARENA.tourney && ARENA.tourney.status === 1;
  const consent = ok
    ? `<b style="color:var(--mint)">✅ scoutable</b>`
    : `<b style="color:var(--coral)">🚫 opted out</b>`;
  const badge = BADGES[health] || BADGES[0];
  const healthy = health === 3;
  // A car can be fielded only if it consents (scoutable) AND is race-ready.
  const canField = ok && healthy;
  const notReady = !healthy
    ? `<div class="sub" style="margin-top:12px;border-left:3px solid var(--coral);padding-left:10px">
         <b style="color:var(--coral)">Not race-ready.</b> Duds lose 100-0, so only 🟢 race-ready cars can be
         fielded. A dud rebuilds its record in league races.</div>` : '';
  showModal(`
    <h2>🔭 ${esc(name || shortAddr)}</h2>
    <div class="sub" style="font-family:monospace;font-size:11.5px;word-break:break-all">${esc(addr)}${scoutToken ? ` · pet #${scoutToken}` : ''}</div>
    <div style="margin-top:12px">
      <div class="rewardLine"><span>Finish rating</span><b title="${esc(badge.tip)}">${badge.icon} ${badge.label}</b></div>
      <div class="rewardLine"><span>Maze IQ (situations learned)</span><b>${stats.statesSeen}</b></div>
      <div class="rewardLine"><span>Confidence</span><b>${stats.avgConfidence}%</b></div>
      <div class="rewardLine"><span>Wall-loving habits</span><b>${stats.wallStates}</b></div>
      <div class="rewardLine"><span>Consent</span>${consent}</div>
    </div>
    <div class="sectionTitle" style="margin:14px 0 6px">Board times</div>
    ${times.length
      ? times.map(t => `<div class="rewardLine"><span>${TIER_META[t.tier].icon} ${esc(TIER_META[t.tier].name)}</span><b>${t.steps} steps</b></div>`).join('')
      : '<div class="rec" style="color:var(--ink-dim)">No board times yet.</div>'}
    <div class="sub" style="margin-top:12px;border-left:3px solid var(--amber);padding-left:10px">
      You pay the stake · winnings split <b>70% you / 30% them</b>. A non-training race never
      writes their brain, so fielding cannot damage it.</div>
    ${notReady}
    <div class="modalBtns">
      <button class="btn ghost" id="mCancel">Close</button>
      <button class="btn cyan" id="mTourney" ${canField && registering ? '' : 'disabled'}
        title="${!healthy ? 'Not race-ready: duds lose 100-0' : registering ? '' : 'Only while a tournament is Registering'}">🏆 Enter in tournament</button>
      <button class="btn mint" id="mField" ${canField ? '' : 'disabled'}
        title="${!healthy ? 'Not race-ready: duds lose 100-0' : ''}">⚔️ Field in a duel</button>
    </div>`);
  $('mCancel').onclick = () => { SND.click(); closeModal(); };
  $('mField').onclick = () => {
    fieldingCar = { token: scoutToken, name: name || `pet #${scoutToken}` };
    SND.chime(); closeModal();
    toast(`Fielding ${esc(fieldingCar.name)}. Open or accept a duel in the Arena.`);
    switchTab('arena');
  };
  const tb = $('mTourney');
  if (tb && !tb.disabled) tb.onclick = async () => {
    try {
      await sendTx('registerFor', SEL.tRegisterForToken, ['uint256'], [scoutToken], TOURNEY());
      SND.chime(); closeModal();
      toast(`Entered the tournament fielding ${esc(name || shortAddr)}.`);
      await refreshArena(); await refreshPet();
      renderArena(); renderPetPanel(); renderLeague();
    } catch (e) { /* sendTx already toasts the revert reason */ }
  };
}

async function refreshBoards() {
  try {
    GHOST = await chGhostInfo();
    PACK_INFO = await chPackInfo();   // evolving-boss snapshot (null on pre-pack builds)
    BOARDS = [];
    for (let i = 0; i < TIERS.length; i++) BOARDS.push(await chLeaderboard(i));
  } catch (e) { /* boards are cosmetic; never block play */ }
}

function confirmGhost() {
  SND.click();
  // One commit at a time — a pending challenge must settle before a new stake.
  if (GHOST_COMMIT && GHOST_COMMIT.pending) {
    toast('🕯 Ghost challenge in flight. Settling it…');
    settleGhostNow();
    return;
  }
  const g = GHOST;
  // Retired-to-stud: an exhibition bout against the champion. On-chain the stake
  // is NOT burned and no payout is paid (a wager needs a payout path); the brain
  // stays frozen. We still pass a nominal stake because challengeGhost requires
  // a nonzero value, but it never leaves the wallet.
  const retired = !!(PET && PET.health === 4);
  if (retired) {
    showModal(`
      <h2>👻 Exhibition vs the Ghost</h2>
      <div class="sub">🎪 ${esc(PET.name)} is retired to stud, so this is a show race against the
      reigning <b>champion</b>. <b>Nothing is staked and nothing is won</b>, and its brain stays frozen. Pure exhibition.</div>
      <div class="modalBtns">
        <button class="btn ghost" id="mCancel">Back</button>
        <button class="btn amber" id="mGo">🎪 Race it</button>
      </div>`);
    $('mCancel').onclick = () => { SND.click(); closeModal(); };
    $('mGo').onclick = async () => {
      closeModal();
      toast('👻 Setting up the exhibition…', 1400);
      try {
        await sendTx('challengeGhost', SEL.challengeGhost, ['uint256', 'uint8', 'uint256'], [SELECTED, highestUnlocked(), 1]);
      } catch (e) { return; }
      await refreshPet(); renderPetPanel();
      const c = GHOST_COMMIT;
      await settleGhostNow(c ? c.tierIdx : highestUnlocked(), c ? c.multPct : (GHOST_MULT ?? 180));
    };
    return;
  }
  const max = Math.min(500, PET.bytes);
  if (max < 1) { toast('You need BYTES to stake.'); return; }
  const suggested = Math.max(1, Math.min(25, Math.floor(PET.bytes / 4)));
  const mult = GHOST_MULT ?? 180;
  showModal(`
    <h2>👻 Challenge the Ghost</h2>
    <div class="sub">You face the pack's reigning <b>champion</b>. The Ghost is an evolving pack of 4 brains that
    learns from every practice run anyone takes${PACK_INFO ? ` (Gen ${PACK_INFO.generation})` : ''}. Head-to-head, no rivals.<br><br>
    Your stake is <b>burned on every attempt</b>, the moment you commit. A win pays
    <b>${(mult / 100).toFixed(2)}×</b>, and that rate <b>drops each time you try today</b>
    (${mult}% now, floor 100%), so retrying until you win is allowed but stops paying.
    The payout itself lands once a day.<br><br>
    The race settles a few blocks later on dice that <b>don't exist yet</b> when you
    stake, so nobody can peek at the outcome first. Training is frozen until it settles.</div>
    <div style="margin-top:14px"><input type="text" id="stakeInput" value="${suggested}"></div>
    <div class="sub" style="margin-top:6px">You hold ${PET.bytes} BYTES · max stake 500</div>
    <div class="modalBtns">
      <button class="btn ghost" id="mCancel">Back</button>
      <button class="btn amber" id="mGo">Stake &amp; race</button>
    </div>`);
  $('mCancel').onclick = () => { SND.click(); closeModal(); };
  $('mGo').onclick = async () => {
    const stake = Math.floor(Number($('stakeInput').value) || 0);
    if (!(stake > 0) || stake > max) { toast('Pick a stake you can cover.'); return; }
    closeModal();
    // Two-phase commit-reveal: the tx below only COMMITS (burns the stake, locks
    // the rate, fixes a future seed block) — the race happens in settleGhost.
    toast('👻 Committing your stake…', 1400);
    try {
      await sendTx('challengeGhost', SEL.challengeGhost, ['uint256', 'uint8', 'uint256'], [SELECTED, highestUnlocked(), stake]);
    } catch (e) { return; }
    await refreshPet(); renderPetPanel();   // pending banner + frozen Train, immediately
    const c = GHOST_COMMIT;
    if (c && c.pending) toast(`⏳ The dice lock at block ${c.targetBlock}. Settling…`, 2200);
    await settleGhostNow(c ? c.tierIdx : highestUnlocked(), c ? c.multPct : mult);
  };
}

// ---- commit-reveal settlement -------------------------------------------
// Wait until the chain is PAST `target` (blockhash(target) must exist). On a
// backend with no eth_blockNumber (the demo) return immediately — the demo's
// settle is always ready. On anvil blocks only advance with txs, so nudge with
// a few no-op evm_mine calls; if that RPC is unavailable too, just keep polling.
async function waitPastBlock(target) {
  let mines = 0;
  for (let i = 0; i < 200; i++) {
    let bn = null;
    try { bn = parseInt(await RPC.rpc('eth_blockNumber', []), 16); } catch (e) { return; }
    if (!Number.isFinite(bn)) return;
    if (bn > target) return;
    if (mines < 8) {
      try { await RPC.rpc('evm_mine', []); mines++; continue; }
      catch (e) { mines = 99; toast('⏳ Waiting for blocks…', 1200); }
    }
    await new Promise(r => setTimeout(r, 700));
  }
}
// GhostRearmed(address indexed player, uint64 targetBlock) — topic0 precomputed
// with `cast keccak` (no in-browser keccak, same convention as the SEL map).
const GHOST_REARMED_TOPIC = '0x7b5b0a5aef9cf00d9127a76c6cac57f032ee7dfb203407339fb3b5b15d0d6137';
// Pull the re-arm event out of a settleGhost receipt: returns the NEW
// targetBlock, or null when the tx actually settled (or the backend's receipt
// carries no logs — the caller then falls back to polling the commit).
function decodeGhostRearmed(rec, player) {
  if (!rec || !Array.isArray(rec.logs)) return null;
  for (const lg of rec.logs) {
    if (!lg || !lg.topics || lg.topics[0] !== GHOST_REARMED_TOPIC) continue;
    const who = String(lg.topics[1] || '').slice(-40).toLowerCase();
    if (who && player && who !== String(player).slice(-40).toLowerCase()) continue;
    const bn = parseInt(lg.data, 16);
    if (Number.isFinite(bn)) return bn;
  }
  return null;
}
// Settle the caller's pending ghost commit (permissionless on-chain) and show
// the result the way the old single-tx flow did. If the seed block aged out of
// the 256-block blockhash window the contract RE-ARMS (commit stays pending,
// new targetBlock) — the settle receipt says so via GhostRearmed, so wait past
// the event's exact block and settle again. tierIdx/multPct may be passed from
// the commit we just made; otherwise they are read from the live commit.
async function settleGhostNow(tierIdx, multPct) {
  let c = GHOST_COMMIT && GHOST_COMMIT.pending ? GHOST_COMMIT : await chGhostCommit();
  if (!c || !c.pending) { toast('No ghost challenge pending.'); return; }
  if (tierIdx == null) tierIdx = c.tierIdx;
  if (multPct == null) multPct = c.multPct;
  const winsBefore = GHOST ? GHOST.wins : 0;
  for (let round = 0; round < 4 && c && c.pending; round++) {
    await waitPastBlock(c.targetBlock);
    let rec = null;
    try { rec = await sendTx('settleGhost', SEL.settleGhost, ['address'], [RPC.from]); }
    catch (e) { return; }
    const rearmedTo = decodeGhostRearmed(rec, RPC.from);
    if (rearmedTo != null) {
      c = { ...c, pending: true, targetBlock: rearmedTo };
      toast(`⏱ The dice block expired. Re-armed, settling at block ${rearmedTo}…`, 2600);
      continue;
    }
    c = await chGhostCommit();   // no logs on this backend — poll pending instead
    if (c && c.pending)   // re-armed: seed aged past the blockhash window
      toast(`⏱ The dice block expired unused. Re-armed to block ${c.targetBlock}, settling again…`, 2600);
  }
  await refreshPet(); await refreshBrain(); await refreshBoards();
  GHOST_COMMIT = c;
  renderPetPanel(); renderLeague();
  if (c && c.pending) { toast('⏳ Still pending. Hit "Settle now" once more blocks land.'); return; }
  if (GHOST && GHOST.wins > winsBefore)
    toast(`👻 Win paid at the committed ${(multPct / 100).toFixed(2)}× rate.`, 2600);
  try {
    const lr = await chGetLastRace();
    playReplay(lr, tierIdx, { ghost: true });
  } catch (e) {}
}

function highestUnlocked() {
  let t = 0;
  for (let i = 1; i < TIERS.length; i++) if (tierUnlocked(i)) t = i;
  return t;
}

async function runDaily() {
  SND.click();
  toast('📅 Generating today\'s maze on-chain…', 1600);
  try {
    await sendTx('runDaily', SEL.runDaily, ['uint256'], [SELECTED]);
    const lr = await chGetLastRace();
    await refreshPet(); await refreshBrain(); await refreshBoards();
    // the daily maze is not one of the five tiers — fetch today's track for the replay
    const [day] = await RPC.call(GAME(), SEL.today, [], [], ['uint']);
    const [stored] = await RPC.call(GAME(), SEL.dailyTrackOf, ['uint32'], [day], ['uint']);
    const track = await chGetTrack(stored > 0 ? stored - 1 : 900 + (day % 100));
    playReplay(lr, highestUnlocked(), { daily: true, track });
  } catch (e) {}
}

// The daily maze can also be run for a stake — a finish pays dailyMultPct% of it,
// decaying 180→100 per attempt today. The plain runDaily() above is untouched.
async function runDailyWagered(stake) {
  SND.click();
  closeModal();
  toast(`📅 Daily wager on: staking ${stake} BYTES…`, 1600);
  try {
    await sendTx('runDailyWagered', SEL.runDailyWagered, ['uint256', 'uint256'], [SELECTED, stake]);
    const lr = await chGetLastRace();
    await refreshPet(); await refreshBrain(); await refreshBoards();
    const [day] = await RPC.call(GAME(), SEL.today, [], [], ['uint']);
    const [stored] = await RPC.call(GAME(), SEL.dailyTrackOf, ['uint32'], [day], ['uint']);
    const track = await chGetTrack(stored > 0 ? stored - 1 : 900 + (day % 100));
    playReplay(lr, highestUnlocked(), { daily: true, track });
  } catch (e) {}
}

async function showDailyModal() {
  SND.click();
  const retired = !!(PET && PET.health === 4);
  // Retired pets run the daily as a FUN exhibition only: the plain run earns
  // nothing (frozen brain, zero payout) and the WAGERED run reverts on-chain
  // (a wager needs a payout path), so we don't offer it.
  if (retired) {
    showModal(`
      <h2>📅 Daily Maze: exhibition</h2>
      <div class="sub">🎪 ${esc(PET.name)} is retired to stud. It can still run today's maze for the
      show, but earns <b>nothing</b> and its brain stays <b>frozen</b>. The wager is closed to retirees.</div>
      <div class="modalBtns"><button class="btn cyan" id="mPlain">🎪 Run for fun</button>
      <button class="btn ghost" id="mCancel">Not now</button></div>`);
    $('mCancel').onclick = () => { SND.click(); closeModal(); };
    $('mPlain').onclick = () => { closeModal(); runDaily(); };
    return;
  }
  let mult = null;
  try { [mult] = await RPC.call(GAME(), SEL.dailyMultPct, ['address'], [RPC.from], ['uint']); } catch (e) {}
  const suggested = Math.max(MIN_BET, Math.min(25, Math.floor((PET.bytes || 0) / 4)));
  showModal(`
    <h2>📅 Daily Maze</h2>
    <div class="sub">A fresh maze generated on-chain, the same for everyone today.
    Finish the plain run for a flat <b>40 BYTES</b>. Win or lose, your League progress is never touched.</div>
    <div class="modalBtns"><button class="btn cyan" id="mPlain">📅 Run daily (free)</button></div>
    <div class="sectionTitle" style="margin:18px 0 8px">Or wager it</div>
    <div class="sub">Stake BYTES on your finish. ${mult != null
      ? `A finish pays <b>${(mult / 100).toFixed(1)}×</b> your stake, and that rate drops each retry today.`
      : 'A finish pays a multiple of your stake that drops each retry today.'}</div>
    <div style="display:flex;gap:8px;align-items:center;margin-top:10px">
      <input type="text" id="dwStake" value="${suggested}" style="width:150px">
      <button class="btn amber" id="mWager" style="flex:1">Race it (wagered)</button>
    </div>
    <div class="modalBtns"><button class="btn ghost" id="mCancel">Not now</button></div>`);
  $('mCancel').onclick = () => { SND.click(); closeModal(); };
  $('mPlain').onclick = () => { closeModal(); runDaily(); };
  $('mWager').onclick = () => {
    const stake = Math.floor(Number($('dwStake').value) || 0);
    if (!(stake >= MIN_BET)) { toast(`Stake at least ${MIN_BET} BYTES.`); return; }
    runDailyWagered(stake);
  };
}

// ------------------------------------------------------------ arena (wagers + tournament)
// The SAME app.js runs against a demo backend that may not have the Wagers /
// Tournament contracts wired, so every read is guarded and a missing address
// degrades to a friendly placeholder rather than breaking the tab or boot.
let ARENA = null;
const arenaBetAmt = {};   // remembers each match's bet input across re-renders
const ZERO_ADDR = '0x0000000000000000000000000000000000000000';
const WEATHER = {
  0:  { name: 'Calm',   icon: '☀️', chip: '☀️ calm' },
  4:  { name: 'Breezy', icon: '🍃', chip: '🍃 breezy' },
  9:  { name: 'Wet',    icon: '🌧', chip: '🌧 wet' },
  15: { name: 'Squall', icon: '⛈', chip: '⛈ squall' },
};
const M_STATUS = ['Open', 'Locked', 'Settled', 'Void'];
const T_STATUS = ['Idle', 'Registering', 'Running', 'Complete'];
function weatherInfo(pct) { return WEATHER[pct] || { name: 'ε +' + pct, icon: '🌡', chip: '🌡 +' + pct }; }

// parimutuel: a winning bet gets its stake back plus a share of the losing pool
// less a 3% rake. Implied payout per 1 BYTES staked on `onA`'s side.
function impliedPayout(m, onA) {
  const win = onA ? m.poolA : m.poolB, lose = onA ? m.poolB : m.poolA;
  if (!win) return null;
  return 1 + (lose * 0.97) / win;
}
function settleReady(m) {
  if (ARENA.blockNow == null) return true;   // no block feed on this backend → just show it
  return ARENA.blockNow >= m.settleBlock;
}

async function chWeather() { return (await RPC.call(GAME(), SEL.weatherPct, [], [], ['uint']))[0]; }
async function chGetMatch(id) {
  const r = await RPC.call(WAGERS(), SEL.wGetMatch, ['uint256'], [id],
    ['address', 'address', 'uint', 'uint', 'uint', 'uint', 'uint', 'uint', 'uint']);
  const m = { id, a: r[0], b: r[1], stake: r[2], tierIdx: r[3], settleBlock: r[4],
              status: r[5], winnerIdx: r[6], poolA: r[7], poolB: r[8],
              carA: 0, carB: 0, myA: 0, myB: 0, claimed: false };
  // The matches(id) auto-getter trails carA,carB — the fielded pet TOKEN ids.
  // Field order VERIFIED against src/Wagers.sol struct Match: a,b,stake,
  // tierIdx,trackId,settleBlock,status,winnerIdx,carA,carB.
  try {
    const g = await RPC.call(WAGERS(), SEL.wMatches, ['uint256'], [id],
      ['address', 'address', 'uint', 'uint', 'uint', 'uint', 'uint', 'uint', 'uint', 'uint']);
    m.carA = g[8]; m.carB = g[9];
  } catch (e) {}
  try {
    m.myA = (await RPC.call(WAGERS(), SEL.wBetOnA, ['uint256', 'address'], [id, RPC.from], ['uint']))[0];
    m.myB = (await RPC.call(WAGERS(), SEL.wBetOnB, ['uint256', 'address'], [id, RPC.from], ['uint']))[0];
    m.claimed = (await RPC.call(WAGERS(), SEL.wClaimed, ['uint256', 'address'], [id, RPC.from], ['bool']))[0];
  } catch (e) {}
  return m;
}
async function chTourney() {
  const r = await RPC.call(TOURNEY(), SEL.tCur, [], [],
    ['uint', 'uint', 'uint', 'uint', 'uint', 'uint', 'uint', 'address']);
  const t = { status: r[0], tierIdx: r[1], trackId: r[2], entryFee: r[3], round: r[4],
              aliveCount: r[5], pool: r[6], champion: r[7], entrants: 0, registered: false, pending: [], alive: [] };
  try { t.entrants = (await RPC.call(TOURNEY(), SEL.tEntrantCount, [], [], ['uint']))[0]; } catch (e) {}
  try { t.registered = (await RPC.call(TOURNEY(), SEL.tRegistered, ['address'], [RPC.from], ['bool']))[0]; } catch (e) {}
  try { t.pending = (await RPC.call(TOURNEY(), SEL.tPending, [], [], ['uint256[]']))[0]; } catch (e) {}
  try { t.alive = (await RPC.call(TOURNEY(), SEL.tAliveList, [], [], ['uint256[]']))[0]; } catch (e) {}
  return t;
}

async function refreshArena() {
  if (!WAGERS() && !TOURNEY()) { ARENA = null; return; }
  const next = { weather: 0, blockNow: null, matches: [], tourney: null };
  try { next.weather = await chWeather(); } catch (e) {}
  try { next.blockNow = parseInt(await RPC.rpc('eth_blockNumber', []), 16); } catch (e) { next.blockNow = null; }
  if (WAGERS()) {
    try {
      const [n] = await RPC.call(WAGERS(), SEL.wCount, [], [], ['uint']);
      for (let i = n - 1; i >= Math.max(0, n - 25); i--) {
        try { next.matches.push(await chGetMatch(i)); } catch (e) {}
      }
    } catch (e) {}
  }
  if (TOURNEY()) { try { next.tourney = await chTourney(); } catch (e) {} }
  // A stale Locked match (seed block aged past the 256-block blockhash window)
  // RE-ARMS on settle: it stays Locked with a NEW future settleBlock — it is
  // never voided/refunded. Detect the settleBlock moving so the card can say so.
  if (ARENA && ARENA.matches) {
    for (const m of next.matches) {
      const prev = ARENA.matches.find(x => x.id === m.id);
      if (prev && prev.status === 1 && m.status === 1 && m.settleBlock > prev.settleBlock)
        REARMED[m.id] = m.settleBlock;
    }
  }
  ARENA = next;
}
// duel id -> settleBlock it re-armed to (client-side; the event isn't decodable)
const REARMED = {};

function renderArena() {
  const p = $('arenaPanel');
  if (!p) return;
  if (!ARENA) {
    p.innerHTML = `<div class="card racePlaceholder"><div class="big">⚔️</div>
      <b>The Arena isn't open here yet.</b><br>
      PvP duels, tournaments and betting appear here once wagering goes live on this chain.</div>`;
    return;
  }
  const A = ARENA, wx = weatherInfo(A.weather), you = RPC.from.toLowerCase();
  const short = (addr) => !addr || addr === ZERO_ADDR ? '—'
    : addr.toLowerCase() === you ? esc(PET.name) : addr.slice(0, 6) + '…' + addr.slice(-4);
  const unlocked = TIERS.map((t, i) => i).filter(i => tierUnlocked(i));

  let html = '';
  // (a) weather strip
  html += `<div class="card ghostCard" style="margin-bottom:14px">
    <div style="display:flex;align-items:center;gap:12px">
      <div class="medal" style="width:54px;height:54px;border-radius:14px;display:grid;place-items:center;font-size:26px;background:var(--card2);border:1px solid var(--line)">${wx.icon}</div>
      <div style="flex:1">
        <h3 style="font-size:16px;letter-spacing:.5px">Today's weather · ${esc(wx.name)} <span style="color:var(--ink-dim);font-weight:600">· nerves +${A.weather}</span></h3>
        <div class="rec">Applied to <b>every</b> car equally, and announced in advance. Bet accordingly.</div>
      </div>
    </div></div>`;

  // (b) PvP duels
  html += `<div class="sectionTitle">⚔️ PvP Duels</div>`;
  const fieldChip = fieldingCar
    ? `<div class="rec" style="display:flex;align-items:center;gap:8px;margin-bottom:10px;color:var(--violet)">
         🔭 Fielding <b>${esc(fieldingCar.name)}</b>'s car · winnings split 70% you / 30% them
         <button class="btn ghost small" id="clearField" style="padding:2px 8px;font-size:11px">✕</button>
       </div>` : '';
  html += `<div class="card" style="padding:14px;margin-bottom:14px">
    ${fieldChip}
    <div style="display:flex;gap:8px;flex-wrap:wrap;align-items:center">
      <select id="chTier" class="tool" style="padding:9px 11px">${unlocked.map(i => `<option value="${i}">${esc(TIER_META[i].name)}</option>`).join('')}</select>
      <input type="text" id="chStake" placeholder="stake (BYTES)" value="${Math.max(MIN_BET, Math.min(25, Math.floor((PET.bytes || 0) / 4)))}" style="width:150px">
      <button class="btn mint small" id="chOpen">${fieldingCar ? '🔭 Field challenge' : '⚔️ Open challenge'}</button>
    </div>
    <div class="hint" style="margin-top:8px">${fieldingCar
      ? `You pay the stake and race <b>${esc(fieldingCar.name)}</b>'s brain. Winnings split 70% you / 30% them. Scout a different car in BOARDS, or ✕ to field your own.`
      : 'Post a stake and a tier. Anyone can accept with a matching stake, then spectators bet on the winner. Scout a rival in BOARDS to field their car instead.'}</div>
  </div>`;
  if (!A.matches.length) html += `<div class="hint" style="margin-bottom:14px">No duels yet. Open the first one above.</div>`;
  html += A.matches.map(m => renderMatchCard(m, you, short)).join('');

  // (c) tournament
  html += `<div class="sectionTitle">🏆 Tournament</div>`;
  html += renderTournamentCard(A.tourney, short, unlocked);

  p.innerHTML = html;
  wireArena();
}

function renderMatchCard(m, you, short) {
  const meta = TIER_META[m.tierIdx] || { icon: '🏁', name: 'Tier ' + m.tierIdx };
  const isA = m.a && m.a.toLowerCase() === you;
  const isB = m.b && m.b !== ZERO_ADDR && m.b.toLowerCase() === you;
  const party = isA || isB;
  // cars are pet TOKEN ids now — show which brain races for each side.
  const fieldNote = (fielder, car) => (car && Number(car) > 0)
    ? `<div class="rec" style="color:var(--violet);font-size:11.5px">racing pet #${Number(car)}</div>` : '';
  let body = '';
  if (m.status === 0) {                                  // Open
    body = `<div class="rec">Challenger <b>${short(m.a)}</b> · stake <b>${m.stake} BYTES</b> · ${meta.icon} ${esc(meta.name)}</div>
      ${fieldNote(m.a, m.carA)}
      <div class="modalBtns" style="margin-top:10px">
        ${isA ? `<button class="btn ghost small" data-cancel="${m.id}">Cancel</button>`
              : `<button class="btn mint small" data-accept="${m.id}">Accept (${m.stake} BYTES)</button>`}
      </div>`;
  } else if (m.status === 1) {                           // Locked — betting open
    const impA = impliedPayout(m, true), impB = impliedPayout(m, false);
    // Seed-block status. A re-armed match (stale seed aged out at settle) stays
    // Locked with a fresh future settleBlock — betting reopens; never voided.
    const seedNote = ARENA.blockNow != null && m.settleBlock > ARENA.blockNow
      ? `<div class="rec" style="font-size:11.5px;color:var(--amber)">⏱ ${REARMED[m.id] === m.settleBlock
          ? `re-armed: settles at block ${m.settleBlock} (betting reopened)`
          : `dice lock at block ${m.settleBlock}, bets close then`}</div>` : '';
    body = `<div class="rec">${short(m.a)} vs ${short(m.b)} · ${meta.icon} ${esc(meta.name)} · stake ${m.stake}</div>
      ${seedNote}
      <div style="display:grid;grid-template-columns:1fr 1fr;gap:10px;margin-top:10px">
        <div class="card" style="padding:10px 12px">
          <b style="color:var(--mint)">A · ${short(m.a)}</b>
          ${fieldNote(m.a, m.carA)}
          <div class="rec">pool ${m.poolA} BYTES · ${impA ? impA.toFixed(2) + '× per BYTES' : 'first bet sets odds'}</div>
          ${m.myA ? `<div class="rec" style="color:var(--mint)">your bet: ${m.myA}</div>` : ''}
        </div>
        <div class="card" style="padding:10px 12px">
          <b style="color:var(--cyan)">B · ${short(m.b)}</b>
          ${fieldNote(m.b, m.carB)}
          <div class="rec">pool ${m.poolB} BYTES · ${impB ? impB.toFixed(2) + '× per BYTES' : 'first bet sets odds'}</div>
          ${m.myB ? `<div class="rec" style="color:var(--cyan)">your bet: ${m.myB}</div>` : ''}
        </div>
      </div>
      <div style="display:flex;gap:8px;flex-wrap:wrap;align-items:center;margin-top:10px">
        <input type="text" data-betamt="${m.id}" placeholder="bet (min ${MIN_BET})" value="${arenaBetAmt[m.id] || MIN_BET}" style="width:130px">
        <button class="btn mint small" data-beta="${m.id}">Back A</button>
        <button class="btn cyan small" data-betb="${m.id}">Back B</button>
        ${settleReady(m) ? `<button class="btn amber small" data-settle="${m.id}">🏁 Run race</button>` : ''}
      </div>`;
  } else if (m.status === 2) {                           // Settled
    const won = m.winnerIdx === 0 ? m.a : m.b;
    const wonCar = m.winnerIdx === 0 ? m.carA : m.carB;
    const hasWinningBet = (m.winnerIdx === 0 ? m.myA : m.myB) > 0;
    body = `<div class="rec">Winner: <b>${m.winnerIdx === 0 ? 'A' : 'B'} · ${short(won)}</b> · ${meta.icon} ${esc(meta.name)}</div>
      ${fieldNote(won, wonCar)}
      <div class="modalBtns" style="margin-top:10px">
        ${hasWinningBet && !m.claimed ? `<button class="btn mint small" data-claim="${m.id}">Claim winnings</button>` : ''}
        ${party ? `<button class="btn ghost small" data-watch="${m.id}" data-tier="${m.tierIdx}">🎬 Watch replay</button>` : ''}
      </div>`;
  } else {                                               // Void
    body = `<div class="rec">Voided · stakes returned. ${meta.icon} ${esc(meta.name)}</div>`;
  }
  return `<div class="card ghostCard" id="arena-match-${m.id}" style="margin-bottom:12px">
    <div style="display:flex;align-items:center;justify-content:space-between">
      <h4>Duel #${m.id}</h4>
      <span style="color:var(--ink-dim);font-size:11.5px;font-weight:700;letter-spacing:1px;text-transform:uppercase">${M_STATUS[m.status] || '?'}</span>
    </div>${body}</div>`;
}

function renderTournamentCard(t, short, unlocked) {
  if (!t) return `<div class="hint">Tournament not available on this backend.</div>`;
  const meta = TIER_META[t.tierIdx] || { icon: '', name: '' };
  let body = '';
  if (t.status === 0) {                                  // Idle
    body = `<div class="rec">No tournament running.</div>
      <div style="display:flex;gap:8px;flex-wrap:wrap;align-items:center;margin-top:10px">
        <select id="tvTier" class="tool" style="padding:9px 11px">${unlocked.map(i => `<option value="${i}">${esc(TIER_META[i].name)}</option>`).join('')}</select>
        <input type="text" id="tvFee" placeholder="entry fee" value="10" style="width:120px">
        <button class="btn mint small" id="tvCreate">Create (owner)</button>
      </div>`;
  } else if (t.status === 1) {                           // Registering
    body = `<div class="rec"><b>${t.entrants}</b> entrant${t.entrants === 1 ? '' : 's'} · entry fee <b>${t.entryFee} BYTES</b> · ${meta.icon} ${esc(meta.name)}</div>
      <div class="modalBtns" style="margin-top:10px">
        <button class="btn mint small" id="tvRegister" ${t.registered ? 'disabled' : ''}>${t.registered ? 'Registered ✓' : `Enter (${t.entryFee} BYTES)`}</button>
        <button class="btn amber small" id="tvStart">Start (owner)</button>
      </div>`;
  } else if (t.status === 2) {                           // Running
    const links = (t.pending || []).map(id => `<button class="btn ghost small" data-jump="${id}">Bet duel #${id}</button>`).join(' ');
    body = `<div class="rec">Round <b>${t.round}</b> · <b>${t.aliveCount}</b> still alive · pool <b>${t.pool} BYTES</b></div>
      ${(t.pending && t.pending.length) ? `<div style="display:flex;gap:8px;flex-wrap:wrap;margin-top:10px">${links}</div>`
        : '<div class="rec" style="margin-top:8px">No pending matches this round.</div>'}
      <div class="modalBtns" style="margin-top:10px"><button class="btn cyan small" id="tvAdvance">Advance round</button></div>`;
  } else {                                               // Complete
    body = `<div class="champ" style="margin:10px 0 0">👑 Champion: ${short(t.champion)} · pool ${t.pool} BYTES paid</div>`;
  }
  return `<div class="card ghostCard">
    <div style="display:flex;align-items:center;justify-content:space-between">
      <h4>🏆 Tournament</h4>
      <span style="color:var(--ink-dim);font-size:11.5px;font-weight:700;letter-spacing:1px;text-transform:uppercase">${T_STATUS[t.status] || '?'}</span>
    </div>${body}</div>`;
}

// shared: send an arena tx to `to`, then refresh + re-render the affected panels
async function arenaTx(label, sel, types, args, to) {
  try {
    await sendTx(label, sel, types, args, to);
    SND.chime();
    await refreshArena(); await refreshPet(); await refreshBoards();
    renderArena(); renderPetPanel(); renderLeague();
  } catch (e) { /* toast shown by sendTx */ }
}
async function arenaBet(id, onA) {
  const amt = Math.floor(Number(arenaBetAmt[id]) || MIN_BET);
  if (!(amt >= MIN_BET)) { toast(`Minimum bet is ${MIN_BET} BYTES.`); return; }
  await arenaTx('bet', SEL.wBet, ['uint256', 'bool', 'uint256'], [id, onA, amt], WAGERS());
  toast(`Bet placed on ${onA ? 'A' : 'B'}.`);
}
async function arenaWatch(id, tierIdx) {
  try { playReplay(await chGetLastRace(), tierIdx, { pvp: true }); }
  catch (e) { toast('No replay available for that duel.'); }
}

// Pre-flight the NotRaceReady() gate: a car TOKEN must be HEALTHY
// (healthOfToken==3) to be fielded. On chain the revert carries no decodable
// reason, so check first and toast a friendly message instead of a bare
// "tx reverted". A missing view (old backend) → don't block; let the tx go.
async function raceReady(carToken) {
  try { return (await RPC.call(GAME(), SEL.healthOfToken, ['uint256'], [carToken], ['uint8']))[0] === 3; }
  catch (e) { return true; }
}
function wireArena() {
  const openBtn = $('chOpen');
  if (openBtn) openBtn.onclick = async () => {
    const tier = +($('chTier').value);
    const stake = Math.floor(Number($('chStake').value) || 0);
    if (!(stake >= MIN_BET)) { toast(`Stake must be at least ${MIN_BET} BYTES.`); return; }
    // Token-native only: you always field a specific pet TOKEN — the scouted
    // one if queued, else your SELECTED pet.
    const car = fieldingCar ? fieldingCar.token : SELECTED;
    const carName = fieldingCar ? fieldingCar.name : PET.name;
    if (!await raceReady(car)) { toast(`🔴 ${esc(carName)} isn't race-ready. Duds lose 100-0, so build its record in league races.`); return; }
    await arenaTx(fieldingCar ? 'fieldChallenge' : 'openChallenge',
      SEL.wOpenFor, ['uint8', 'uint256', 'uint256'], [tier, stake, car], WAGERS());
  };
  const cf = $('clearField');
  if (cf) cf.onclick = () => { fieldingCar = null; SND.click(); renderArena(); };
  const q = (sel) => document.querySelectorAll(sel);
  // acceptFor is token-native: field the queued scouted token or your SELECTED pet.
  q('[data-accept]').forEach(b => b.onclick = async () => {
    const car = fieldingCar ? fieldingCar.token : SELECTED;
    const carName = fieldingCar ? fieldingCar.name : PET.name;
    if (!await raceReady(car)) { toast(`🔴 ${esc(carName)} isn't race-ready. Duds lose 100-0, so build its record in league races.`); return; }
    return arenaTx(fieldingCar ? 'fieldAccept' : 'accept',
      SEL.wAcceptFor, ['uint256', 'uint256'], [+b.dataset.accept, car], WAGERS());
  });
  q('[data-cancel]').forEach(b => b.onclick = () => arenaTx('cancel', SEL.wCancel, ['uint256'], [+b.dataset.cancel], WAGERS()));
  // Settle may RE-ARM instead of racing (seed block aged out of the blockhash
  // window): the match stays Locked with a new future settleBlock. Say so —
  // nothing was voided or refunded.
  q('[data-settle]').forEach(b => b.onclick = async () => {
    const id = +b.dataset.settle;
    await arenaTx('settle', SEL.wSettle, ['uint256'], [id], WAGERS());
    const m2 = ARENA && ARENA.matches && ARENA.matches.find(x => x.id === id);
    if (m2 && m2.status === 1) {
      REARMED[id] = m2.settleBlock;
      toast(`⏱ The dice block expired, so duel #${id} re-armed. It settles at block ${m2.settleBlock}, and betting stays open.`, 3400);
      renderArena();
    }
  });
  q('[data-claim]').forEach(b => b.onclick = () => arenaTx('claim', SEL.wClaim, ['uint256'], [+b.dataset.claim], WAGERS()));
  q('[data-betamt]').forEach(inp => inp.oninput = () => { arenaBetAmt[inp.dataset.betamt] = inp.value; });
  q('[data-beta]').forEach(b => b.onclick = () => arenaBet(+b.dataset.beta, true));
  q('[data-betb]').forEach(b => b.onclick = () => arenaBet(+b.dataset.betb, false));
  q('[data-watch]').forEach(b => b.onclick = () => arenaWatch(+b.dataset.watch, +b.dataset.tier));
  q('[data-jump]').forEach(b => b.onclick = () => {
    const el2 = $('arena-match-' + b.dataset.jump);
    if (el2) { el2.scrollIntoView({ behavior: 'smooth', block: 'center' });
      el2.style.outline = '2px solid var(--amber)'; setTimeout(() => { el2.style.outline = ''; }, 1400); }
    else toast('That match isn\'t in the list.');
  });
  const tvCreate = $('tvCreate');
  if (tvCreate) tvCreate.onclick = () => {
    const tier = +($('tvTier').value), fee = Math.floor(Number($('tvFee').value) || 0);
    arenaTx('create', SEL.tCreate, ['uint8', 'uint256'], [tier, fee], TOURNEY());
  };
  const tvReg = $('tvRegister'); if (tvReg && !tvReg.disabled) tvReg.onclick = () => arenaTx('register', SEL.tRegisterForToken, ['uint256'], [SELECTED], TOURNEY());
  const tvStart = $('tvStart'); if (tvStart) tvStart.onclick = () => arenaTx('start', SEL.tStart, [], [], TOURNEY());
  const tvAdv = $('tvAdvance');
  if (tvAdv) tvAdv.onclick = async () => {
    try {
      await sendTx('advanceRound', SEL.tAdvance, [], [], TOURNEY());
      SND.chime(); await refreshArena(); await refreshPet(); renderArena(); renderPetPanel();
    } catch (e) { toast('Settle all matches first.'); }   // reverts while any match is unsettled
  };
}

// ------------------------------------------------------------ garage
function renderGarage() {
  const bp = brainSummary(BRAIN);
  $('statsRow').innerHTML = `
    <div class="stat"><span class="k">Races</span><span class="v">${PET.races}</span></div>
    <div class="stat"><span class="k">Wins</span><span class="v">${PET.wins}</span></div>
    <div class="stat"><span class="k">Training runs</span><span class="v">${PET.trainRaces}</span></div>
    <div class="stat"><span class="k">Situations learned</span><span class="v">${bp.statesSeen}</span></div>
    <div class="stat"><span class="k">Suspect habits</span><span class="v" title="Situations where the brain's favorite move points straight at a wall">${bp.wallStates}</span></div>
    <div class="stat"><span class="k">Learning rate</span><span class="v">${ALPHAS[PET.upgrades[2]]}</span></div>`;
  const items = [
    { k: 0, name: '🍩 Gourmet Snacks', lvls: 2, costs: SNACK_UPG_COST,
      desc: `Meals keep ${esc(PET.name)} full for ${SATIATION_MIN[PET.upgrades[0]]} → ${SATIATION_MIN[Math.min(2, PET.upgrades[0] + 1)]} minutes.` },
    { k: 1, name: '🎧 Focus Chip', lvls: 3, costs: FOCUS_COST,
      desc: `Calms race-day nerves (now ${PET.raceEpsPct}%). Fewer random wobbles.` },
    { k: 2, name: '📚 Tutor Chip', lvls: 3, costs: TUTOR_COST,
      desc: `Learning rate ${ALPHAS[PET.upgrades[2]]} → ${ALPHAS[Math.min(3, PET.upgrades[2] + 1)]}. Training sinks in faster.` },
  ];
  $('shopGrid').innerHTML = '';
  for (const it of items) {
    const lvl = PET.upgrades[it.k];
    const maxed = lvl >= it.lvls;
    const cost = maxed ? null : it.costs[lvl];
    const item = el(`<div class="card shopItem">
      <div class="rowline"><h4>${it.name}</h4>
        <div class="lvlpips">${Array.from({ length: it.lvls }, (_, p) => `<i class="${p < lvl ? 'on' : ''}"></i>`).join('')}</div></div>
      <div class="desc">${maxed ? 'Fully upgraded. Gleaming.' : it.desc}</div>
      <button class="btn cyan small" ${maxed || PET.bytes < cost ? 'disabled' : ''} data-buy="${it.k}">
        ${maxed ? 'MAXED' : `Upgrade · ${cost}🪙`}</button>
    </div>`);
    $('shopGrid').appendChild(item);
  }
  $('shopGrid').querySelectorAll('[data-buy]').forEach(b => b.onclick = async () => {
    try {
      await sendTx('upgrade', SEL.buyUpgrade, ['uint256', 'uint8'], [SELECTED, +b.dataset.buy]);
      await refreshPet(); SND.chime(); toast('Upgrade installed ✨'); renderAll(); tutEvent('spent');
    } catch (e) {}
  });
  // "Back to school" — the dud-brain escape hatch, in life-stage language.
  // Highlighted when healthOf reports DUD (code 1): the 🔴 "needs a fresh start"
  // state. This card is already correct copy, so keep it as the fix path.
  const stuck = PET.health === 1;
  const retiredPet = PET.health === 4;
  $('shopGrid').appendChild(el(`<div class="card shopItem">
    <div class="rowline"><h4>🎒 Send it back to school</h4></div>
    <div class="desc">${retiredPet
      ? `<b style="color:var(--amber)">${esc(PET.name)} is retired to stud.</b> Its brain is the bloodline product buyers pay for. Wiping it would cheat them, so a stud's slate is sealed for good.`
      : stuck
      ? `<b style="color:var(--amber)">${esc(PET.name)} has habits school can't fix</b>: plenty of practice, races entered, never a finish. About 1 brain in 5 wires itself into a confident wrong loop. A clean slate is the cure, not more drills.`
      : 'Wipe what it learned and start the learning schedule over. Free, and only for the rare pet that wires itself into a loop more training cannot fix.'}</div>
    <button class="btn ${stuck ? 'amber' : 'ghost'} small" id="clearHeadBtn"
      ${retiredPet ? 'disabled title="A stud\'s instincts are sealed. Its brain is the bloodline product."'
        : PET.frozen ? 'disabled title="🕯 Ghost challenge in flight for this pet. Settle it first."' : ''}>${stuck ? '🎒 Fresh start' : 'Clear its head'}</button>
  </div>`));
  $('clearHeadBtn').onclick = async () => {
    if (PET.health === 4) { toast("A stud's instincts are sealed. Its brain is the bloodline product."); return; }
    // clearHead reverts GhostPending() while THIS pet's commit is live (the
    // frozen brain is the anti-regrind property) — pre-flight it.
    if (PET.frozen) { toast('🕯 Ghost challenge in flight for this pet. Settle it first.'); return; }
    if (!confirm(`Wipe everything ${PET.name} has learned?`)) return;
    try {
      await sendTx('clearHead', SEL.clearHead, ['uint256'], [SELECTED]);
      await refreshPet(); await refreshBrain();
      SND.chime(); toast(`${esc(PET.name)} blinks. A clean slate. 🧽`);
      renderAll();
    } catch (e) {}
  };

  renderPitLocker();

  $('paintRow').innerHTML = '';
  PAINTS.forEach((c, i) => {
    const owned = (PET.paintsOwned & (1 << i)) !== 0;
    const sw = el(`<div class="swatch ${owned ? 'owned' : ''} ${PET.paint === i ? 'equipped' : ''}" style="background:${c}">
      ${owned ? '' : `<span class="price">${PAINT_PRICE}🪙</span>`}</div>`);
    sw.onclick = async () => {
      if (!owned && PET.bytes < PAINT_PRICE) { toast('Not enough Bytes for that paint.'); return; }
      try {
        await sendTx('paint', SEL.buyPaint, ['uint256', 'uint8'], [SELECTED, i]);
        LIVERY.clear();   // equipping stock paint resprays over a scanned livery
        await refreshPet(); SND.chime(); renderAll(); tutEvent('spent');
        if (!owned) questEvent('painted');   // a purchase, not a re-equip
      } catch (e) {}
    };
    $('paintRow').appendChild(sw);
  });

  // Paint Booth + Mod Bay live under the swatches. JS-injected into the Paint
  // Bay card so ui/index.html stays untouched and both builds inherit it.
  let booth = $('boothRow');
  if (!booth) { booth = el('<div id="boothRow"></div>'); $('paintRow').insertAdjacentElement('afterend', booth); }
  const liv = LIVERY.get();
  booth.innerHTML = `
    <div style="display:flex;gap:10px;align-items:center;margin-top:10px;flex-wrap:wrap">
      <button class="btn ghost small" id="boothBtn">📸 Upload a picture → wear it</button>
      ${liv ? `<span class="rec" style="color:var(--ink-dim)">wearing a wrap
        <span style="display:inline-block;width:12px;height:12px;border-radius:4px;background:${liv.body};vertical-align:-2px;border:1px solid var(--line)"></span>
        <a id="boothClear" style="cursor:pointer;text-decoration:underline">respray stock</a></span>` : ''}
      ${!window.NET_LABEL && liv && liv.skin ? (liv.synced
        ? `<span class="rec" style="color:var(--mint)">🛰 published</span>`
        : `<button class="btn ghost small" id="wrapPubBtn" title="Store it in the wrap vault. Rivals see it on the boards.">🛰 Show it off</button>`) : ''}
    </div>
    <div class="rec" style="color:var(--ink-dim);margin-top:4px">Made it with your favorite AI? Drew it yourself? The Workshop wraps your runner in it, all on-device. Your picture never leaves the garage.</div>
    <div style="margin-top:12px"><b style="font-size:12.5px">🔩 MOD BAY</b>
      <span class="rec" style="color:var(--ink-dim)"> · earned on the Signpost (BOARDS), never sold</span></div>
    <div style="display:flex;gap:6px;flex-wrap:wrap;margin-top:6px">
      ${MODS.map(mm => {
        const un = MODST.unlocked(mm.id), on = MODST.on(mm.id);
        const lockHint = QUESTS.find(q => q.mod === mm.id);
        return `<button class="btn small ${on ? 'mint' : 'ghost'}" data-mod="${mm.id}" ${un ? '' : 'disabled'}
          title="${un ? mm.desc + (on ? ' · ON' : ' · off') : 'locked: ' + (lockHint ? lockHint.hint : 'see the Signpost')}"
          style="${un ? '' : 'opacity:.4'}">${mm.icon} ${mm.name}</button>`;
      }).join('')}
    </div>`;
  $('boothBtn').onclick = () => { SND.click(); openPaintBooth(); };
  const wpb = $('wrapPubBtn');
  if (wpb) wpb.onclick = () => { SND.click(); publishWrap(); };
  const bclr = $('boothClear');
  if (bclr) bclr.onclick = () => {
    SND.click();
    const wasSynced = !!(LIVERY.get() && LIVERY.get().synced);
    LIVERY.clear(); renderAll(); toast('Stock coat back on.');
    if (wasSynced) unpublishWrap();   // pull it from the vault too, same signature gate
  };
  booth.querySelectorAll('[data-mod]').forEach(btn =>
    btn.onclick = () => { SND.click(); MODST.toggle(btn.dataset.mod); renderGarage(); });

  // Scouting consent — others may field your car for a 70/30 split. Stored as an
  // opt-out on-chain, so a fresh pet is scoutable by default.
  const sc = $('scoutCard');
  if (sc) {
    sc.innerHTML = `<label style="display:flex;gap:12px;align-items:flex-start;cursor:pointer">
      <input type="checkbox" id="scoutToggle" ${MY_SCOUTABLE ? 'checked' : ''}
        style="width:20px;height:20px;margin-top:2px;flex:0 0 auto;accent-color:var(--mint)">
      <span><b>Let others field ${esc(PET.name || 'this pet')} in duels &amp; tournaments</b><br>
      <span class="desc" style="min-height:0">You earn <b>30% of any winnings</b>; your record is never
      touched; your brain cannot be altered.</span></span>
    </label>`;
    $('scoutToggle').onchange = async (e) => {
      const allow = e.target.checked;
      try {
        await sendTx('setScoutable', SEL.setScoutable, ['uint256', 'bool'], [SELECTED, allow]);
        MY_SCOUTABLE = allow; SND.chime();
        toast(allow ? 'Others can now field your car (you keep 30%).' : 'Opted out. Only you can field your car.');
      } catch (err) { e.target.checked = !allow; }   // sendTx toasts the failure
    };
  }
}

// ------------------------------------------------------------ pit locker
// The two race-day consumables. DESIGN LAW (mirrors PocketGP.sol §CONSUMABLES):
// an item modifies the RACE, never the BRAIN, and is only ever spent on the
// ladder-tier race path. Copy states the HONEST measured value and never implies
// a purse profit — a tier-0 purse is 25 BYTES, paid once.
function renderPitLocker() {
  const grid = $('pitGrid');
  if (!grid) return;
  grid.innerHTML = '';
  const w = PET.weather || 0;
  const wi = weatherInfo(w);
  const calm = w === 0;

  // ---- Tonic: steadies the paws (−3 race-eps) for one race ----
  const tonics = PET.tonics || 0;
  const tonicCard = el(`<div class="card shopItem">
    <div class="rowline"><h4>🧪 Steady-Paw Tonic</h4>
      <span class="troph" title="How many you own">own ${tonics}</span></div>
    <div class="desc" title="−3 race nerves for a single ladder race, about +6 to +9 percentage points of win chance. A real but modest edge. It does NOT pay for itself (a tier-0 purse is 25 BYTES, paid once).">
      −3 race nerves for one race. <b>Steadies the paws: a real but modest edge</b>
      (about +6 to +9 points of win chance). Not a money-maker. Buy it for a race you care about.</div>
    <button class="btn cyan small" ${PET.bytes < TONIC_PRICE ? 'disabled' : ''} id="buyTonicBtn">
      Buy · ${TONIC_PRICE}🪙</button>
  </div>`);
  grid.appendChild(tonicCard);

  // ---- Tread: cancels TODAY'S weather for one race ----
  // Weather is deterministic and shared per day. On a calm day (40% of days)
  // there is nothing to cancel, so the item is greyed with save-your-Treads copy.
  const treads = PET.treads || 0;
  const treadCard = el(`<div class="card shopItem"${calm ? ' style="opacity:.6"' : ''}>
    <div class="rowline"><h4>👟 All-Weather Treads</h4>
      <span class="troph" title="How many you own">own ${treads}</span></div>
    <div class="desc" title="Cancels today's shared weather for a single ladder race. Weather hits every car equally. On wet or squall days a Tread is the strongest item (about +20 to +35 points of win chance). On calm days it cancels nothing.">
      Cancels today's weather for one race.
      Today: <span class="troph">${wi.chip}</span>
      ${calm
        ? `<br><b>Calm skies. Save your Treads.</b> Nothing to cancel today.`
        : `<br><b>Strongest on rough days</b> (about +20 to +35 points of win chance in wet or squall).`}</div>
    <button class="btn cyan small" ${calm || PET.bytes < TREAD_PRICE ? 'disabled' : ''} id="buyTreadBtn"
      ${calm ? 'title="Calm skies. A Tread would cancel nothing today."' : ''}>
      ${calm ? 'Calm: save your Treads' : `Buy · ${TREAD_PRICE}🪙`}</button>
  </div>`);
  grid.appendChild(treadCard);

  const bt = $('buyTonicBtn');
  if (bt) bt.onclick = async () => {
    if (PET.bytes < TONIC_PRICE) { toast(`Need ${TONIC_PRICE}🪙 for a Tonic.`); return; }
    try {
      await sendTx('buyTonic', SEL.buyTonic, ['uint256', 'uint16'], [SELECTED, 1]);
      await refreshPet(); SND.chime(); toast('🧪 Tonic stashed in the pit.'); renderAll(); tutEvent('spent');
    } catch (e) {}
  };
  const tr = $('buyTreadBtn');
  if (tr) tr.onclick = async () => {
    if (calm) { toast('☀️ Calm skies. Save your Treads.'); return; }
    if (PET.bytes < TREAD_PRICE) { toast(`Need ${TREAD_PRICE}🪙 for a Tread.`); return; }
    try {
      await sendTx('buyTread', SEL.buyTread, ['uint256', 'uint16'], [SELECTED, 1]);
      await refreshPet(); SND.chime(); toast('👟 Treads stashed in the pit.'); renderAll(); tutEvent('spent');
    } catch (e) {}
  };
}

// ------------------------------------------------------------ training
function openTrainModal() {
  SND.click();
  const unlocked = TIERS.map((t, i) => i).filter(i => tierUnlocked(i));
  showModal(`
    <h2>🧠 Training session</h2>
    <div class="sub">${TRAIN_BATCH} practice runs in a <b>single transaction</b>, each a real
    on-chain race that rewires ${esc(PET.name)}'s brain. Runs start loose (guessing on
    ${PET.trainEpsPct}% of moves) and steady as they go. Practice is free, always.
    A session <b>rotates over every circuit you've unlocked</b> up to the one you pick:
    hammering a single track makes a runner forget the earlier ones.</div>
    <div style="margin-top:14px;display:grid;gap:8px">
      ${unlocked.map(i => `<button class="btn ghost" data-tt="${i}" style="text-align:left">${TIER_META[i].icon} ${TIER_META[i].name}
        <span style="color:var(--ink-dim);font-weight:600">· ${TRACKS[i].w}×${TRACKS[i].h}</span></button>`).join('')}
    </div>
    <div class="modalBtns"><button class="btn ghost" id="mCancel">Not now</button></div>`);
  $('mCancel').onclick = () => { SND.click(); closeModal(); };
  document.querySelectorAll('[data-tt]').forEach(b => b.onclick = () => runTraining(+b.dataset.tt));
}

let lastTrainingReplay = null;
let lastTrainSession = null;   // { before, after, dStates, dConf, note, tierIdx, newIdx }
const TRAIN_BATCH = 20;   // matches PocketGP.MAX_TRAIN_BATCH

async function runTraining(tierIdx) {
  const meta = TIER_META[tierIdx];
  const before = brainSummary(BRAIN);
  showModal(`
    <h2>🏋️ ${esc(PET.name)} is practicing…</h2>
    <div class="sub" id="trainStatus">Sending ${TRAIN_BATCH} practice runs to the chain in one transaction…</div>
    <div class="trainbar"><div class="fill" id="trainFill"></div></div>
    <div id="trainChips" style="display:flex;flex-wrap:wrap;gap:4px;margin-top:10px"></div>`, false);
  $('trainFill').style.width = '35%';

  let finishes = 0;
  try {
    // ONE transaction for the whole session — the contract rotates over every
    // unlocked circuit so the pet does not forget the earlier ones.
    await sendTx('trainBatch', SEL.trainBatch, ['uint256', 'uint8', 'uint16'], [SELECTED, tierIdx, TRAIN_BATCH]);
  } catch (e) { closeModal(); return; }
  $('trainFill').style.width = '75%';
  $('trainStatus').textContent = 'Reading back what changed…';

  const lr = await chGetLastRace();
  lastTrainingReplay = { lr, tierIdx };
  await refreshBrain(); await refreshPet(); await refreshBoards();
  const after = brainSummary(BRAIN);
  $('trainFill').style.width = '100%';
  renderAll(); SND.chime();

  const dStates = after.statesSeen - before.statesSeen;
  const dConf = after.avgConfidence - before.avgConfidence;
  tutEvent('trained', { dStates });
  const fmt = (n) => n > 0 ? `<span class="d">+${n}</span>` : n < 0 ? `<span style="color:var(--amber)">${n}</span>` : `<span style="color:var(--ink-dim)">±0</span>`;

  // A confidence DIP is the most confusing thing a player can see, so name it.
  let note;
  if (dStates > 0 && dConf < 0) {
    note = `<b>Confidence dipped, and that is good.</b> ${esc(PET.name)} met
      <b>${dStates}</b> new situation${dStates === 1 ? '' : 's'} it had never seen. A brand-new
      state starts with no opinion, which drags the average down. The pet knows
      <i>more</i>, it is just less sure about the new parts. Keep training and it climbs back higher.`;
  } else if (dStates === 0 && dConf > 0) {
    note = `No new situations this time. ${esc(PET.name)} spent the session getting
      <b>surer</b> about what it already knew. That is what turns knowledge into fast laps.`;
  } else if (dStates === 0 && dConf <= 0) {
    note = `${esc(PET.name)} is covering old ground on this circuit. Try training on a
      harder one to meet new situations.`;
  } else {
    note = `${esc(PET.name)} learned <b>${dStates}</b> new situation${dStates === 1 ? '' : 's'} and got surer overall. A clean session.`;
  }

  lastTrainSession = { before, after, dStates, dConf, note, tierIdx };
  recordIqPoint(after);

  // No "view or skip" ask — every session ends ON the track, with the brain
  // progress panel live under the pet card and Train again one tap away.
  closeModal();
  renderTrainProg();
  renderIqVisuals();
  playReplay(lastTrainingReplay.lr, lastTrainingReplay.tierIdx, { training: true });
}

// The brain-progress panel under the pet card: last session's deltas, the
// coach's note, and a rerun button. The IQ chart below plots the same story
// over time — one point per session.
function renderTrainProg() {
  const tp = $('trainProg');
  if (!tp) return;
  const s = lastTrainSession;
  if (!s) { tp.style.display = 'none'; return; }
  const fmt = (n) => n > 0 ? `<span class="d">+${n}</span>` : n < 0 ? `<span style="color:var(--amber)">${n}</span>` : `<span style="color:var(--ink-dim)">±0</span>`;
  tp.innerHTML = `
    <div class="tpHead">🧠 Brain progress <span style="letter-spacing:0;text-transform:none;font-weight:600">· last session</span></div>
    <div class="deltaRow"><span>Maze IQ</span><span>${s.before.statesSeen} → <b>${s.after.statesSeen}</b> ${fmt(s.dStates)}</span></div>
    <div class="deltaRow"><span>Confidence</span><span>${s.before.avgConfidence}% → <b>${s.after.avgConfidence}%</b> ${fmt(s.dConf)}</span></div>
    <div class="hint" style="margin-top:4px">${s.note}</div>
    <button class="btn cyan small" id="tpAgain" style="margin-top:10px;width:100%">🏋️ Train again</button>`;
  $('tpAgain').onclick = () => { SND.click(); runTraining(s.tierIdx); };
  tp.style.display = '';
}

// ------------------------------------------------------------ replay engine
let R = null;
const SPEEDS = [[1, 420], [2, 210], [4, 105]];

function decodeReplay(lr, track) {
  const n = lr.numCars;
  const snapshots = [];
  // P3 kind-3 heading reconstruction (QRaceEngine.sol:1676,1283): cars face
  // DOWN (1) at the line; a movement (0-3) or strafe-fire (4-7) action turns
  // the car to face the acted direction AFTER it resolves; JUMP (8) leaves
  // heading unchanged. The replay only carries the raw action nibble, so this
  // is a straightforward forward-pass reconstruction — needed both to orient
  // the car sprite correctly for actions 4-8 (DIRS[lastAction] is meaningless
  // past index 3) and to know which axis a strafe-fire shot along (fireHeading
  // = the heading BEFORE this tick's turn, i.e. the PRE-move heading fire
  // resolves against).
  const heading = new Array(n).fill(1);
  for (let t = 0; t <= lr.ticks; t++) {
    const snap = [];
    for (let c = 0; c < n; c++) {
      const o = (t * n + c) * 3;
      const flags = lr.pbp[o + 2];
      const x = lr.pbp[o], y = lr.pbp[o + 1];
      const lastAction = (flags >> 4) & 0xF;
      // t=0 is the starting snapshot (no action taken yet) — don't let a
      // spurious lastAction=0 there corrupt the default facing.
      const fireHeading = (t > 0 && lastAction >= 4 && lastAction <= 7) ? heading[c] : null;
      if (t > 0 && lastAction <= 7) heading[c] = lastAction & 3; // jump (8) doesn't turn
      snap.push({
        x, y, finished: !!(flags & 1), stuck: !!(flags & 2), hitWall: !!(flags & 4),
        crateSmash: !!(flags & 8),
        lastAction, heading: heading[c], fireHeading, progress: track.grid[y][x].progress,
        sticky: track.grid[y][x].sticky, speedTile: track.grid[y][x].speed,
      });
    }
    snapshots.push(snap);
  }
  const rpsByTick = {};
  for (let i = 0; i + 2 < lr.rps.length; i += 3) {
    (rpsByTick[lr.rps[i]] = rpsByTick[lr.rps[i]] || []).push({ winner: lr.rps[i + 1], loser: lr.rps[i + 2] });
  }
  return { snapshots, rpsByTick };
}

/// P3 FIRE auto-aim, replay-side mirror of QRaceEngine.sol coneTarget: the
/// nearest intact crate within range 3 across `heading`, then its left, then
/// its right perpendicular (backward excluded), walls/hurdles block a shot,
/// an already-smashed crate lets it pass through. Ties (equal range across
/// axes) favor the earlier axis via the `rng < bestRng` bound, exactly as the
/// contract's loop does. Returns the smashed cell index or null.
function coneTargetJS(track, crateAlive, x, y, heading) {
  const axes = [heading, CONE_LEFT[heading], CONE_RIGHT[heading]];
  let bestRng = Infinity, bestCell = -1;
  for (const h of axes) {
    const d = DIRS[h];
    for (let rng = 1; rng <= 3 && rng < bestRng; rng++) {
      const tx = x + d[0] * rng, ty = y + d[1] * rng;
      if (tx < 0 || ty < 0 || tx >= track.w || ty >= track.h) break;
      const t = track.grid[ty][tx];
      if (t.crate) {
        if (crateAlive.has(ty * track.w + tx)) { bestCell = ty * track.w + tx; bestRng = rng; break; }
        // smashed crate: the shot passes through, keep scanning this axis
      } else if (t.wall || t.hurdle) {
        break; // walls and hurdles block the shot
      }
    }
  }
  return bestCell >= 0 ? bestCell : null;
}

/// Rendering-only reconstruction of WHICH crate cell(s) a kind-3 car's
/// crateSmash bit refers to. The replay format carries one bit per car per
/// tick (QRaceEngine.sol:1750 flags byte), not the smashed cell, so this
/// mirrors the engine's two smash paths from what IS available:
///   - CONTACT (any move/strafe-fire action, act<=7): the car tried to step
///     onto an intact crate and was blocked — position unchanged, no wall
///     bounce. Destination = pre-move position + direction*speed.
///   - FIRE (act 4-7): coneTarget's nearest-intact-crate scan along the
///     PRE-move heading (fireHeading), resolved BEFORE the move.
/// A kind-3 car can smash up to two crates in one tick (fire + contact); the
/// single bit can't distinguish 1 from 2, so both paths are checked and both
/// apply if they resolve. If crateSmash is set but neither path resolves
/// (e.g. two cars contest the same crate the same tick — a genuine ordering
/// case the engine's deferred-clear loop handles that this two-path replay
/// heuristic does not), the smash is silently skipped visually: cosmetic
/// only, no gameplay state depends on the render.
function resolveCrateSmashCells(track, crateAlive, p, nx) {
  const cells = [];
  const act = nx.lastAction;
  if (act >= 4 && act <= 7 && nx.fireHeading != null) {
    const hit = coneTargetJS(track, crateAlive, p.x, p.y, nx.fireHeading);
    if (hit != null) cells.push(hit);
  }
  if (act <= 7 && !nx.hitWall && nx.x === p.x && nx.y === p.y) {
    const dir = act <= 3 ? act : act - 4;
    const speed = Math.max(1, p.speedTile || 1);
    const d = DIRS[dir];
    const tx = p.x + d[0] * speed, ty = p.y + d[1] * speed;
    if (tx >= 0 && ty >= 0 && tx < track.w && ty < track.h) {
      const cell = ty * track.w + tx;
      if (track.grid[ty][tx].crate && crateAlive.has(cell) && !cells.includes(cell)) cells.push(cell);
    }
  }
  return cells;
}

function carMeta(tierIdx, training, opts = {}) {
  // Demo "Watch a race first": a spectator race with NO player entrant — both
  // cars are tier rivals, so neither slot is the connected pet.
  if (opts.exhibition) {
    const rv = TIER_META[tierIdx].rivals;
    return { 0: { name: rv[0].name, color: rv[0].color }, 1: { name: rv[1].name, color: rv[1].color } };
  }
  if (opts.meta) return opts.meta;   // campaign/community/IG/bracket replays name their own cars
  const meta = { 0: { name: PET.name, color: petColor() } };
  if (opts.pvp) { meta[1] = { name: 'Challenger', color: '#59d5ff' }; return meta; }
  if (opts.ghost || opts.daily) { meta[1] = { name: 'The Ghost', color: '#c9d1e6' }; return meta; }
  if (!training) TIER_META[tierIdx].rivals.forEach((r, j) => meta[1 + j] = { name: r.name, color: r.color });
  return meta;
}

let rafPending = false;
function scheduleRaceFrame() {
  if (rafPending) return;
  rafPending = true;
  requestAnimationFrame((n) => { rafPending = false; raceFrame(n); });
}
// fallback driver: embedded/backgrounded contexts throttle rAF to a crawl;
// a plain interval keeps the replay moving at ~22fps regardless.
setInterval(() => { if (R && performance.now() - R.lastFrame > 90) raceFrame(performance.now()); }, 45);

// P2 crate overlay, replay side (QRaceEngine.Sim.crateIntact mirror): every
// CRATE cell starts intact, race-local, reset per replay. processTickEvents
// deletes cells as smashes resolve; drawRace consults this set to decide
// whether a crate tile still renders as a box or has collapsed to road.
function buildCrateAliveSet(track) {
  const s = new Set();
  for (let y = 0; y < track.h; y++) for (let x = 0; x < track.w; x++)
    if (track.grid[y][x].crate) s.add(y * track.w + x);
  return s;
}

// L2 step 4 default ripen TIMER (QRaceEngine.DEFAULT_RIPEN_TICKS). Since
// 2026-09-27 the RaceReplay event carries the race's EFFECTIVE ripenTicks, so
// this is only the FALLBACK for legacy (5-field) logs / older demo backends.
const DEFAULT_RIPEN_TICKS = 3;

// L2 CARRY item overlay (QRaceEngine.Sim.itemPresent mirror): every PICKUP_ITEM
// (0x90) cell starts with an item present, race-local, reset per replay. A pickup
// deletes the cell (v1 = no respawn) exactly as a crate smash deletes a crate
// cell; drawRace consults this set to decide whether an item glyph still renders.
function buildItemAliveSet(track) {
  const s = new Set();
  for (let y = 0; y < track.h; y++) for (let x = 0; x < track.w; x++)
    if (track.grid[y][x].item) s.add(y * track.w + x);
  return s;
}

// L2 step 2b PLOT state overlay (QRaceEngine.Sim.plotState + plotTendTick mirror):
// one entry per PLOT (0xD0) cell, race-local. Each entry tracks the STORED state
// (untended/tended/harvested) + the tick it was tended; RIPE is DERIVED lazily
// from tendTick + ripenTicks (plotDisplayState), never stored — exactly the
// engine's plotStateAt discipline (no per-tick cell scan). Empty on plot-free
// tracks, so every legacy replay is untouched.
function buildPlotState(track) {
  const m = new Map();
  for (let y = 0; y < track.h; y++) for (let x = 0; x < track.w; x++)
    if (track.grid[y][x].plot) m.set(y * track.w + x, { st: 0 /*P_UNTENDED*/, tendTick: 0 });
  return m;
}

// Mirror of QRaceEngine.plotStateAt: a P_TENDED (1) plot reads P_RIPE (2) once
// `ripenTicks` ticks have elapsed since it was tended. `atTick` is the observation
// tick (the engine reads s.tick; processTickEvents(i) resolves contact at tick i,
// exactly the pre-increment s.tick that tended the cell). States: 0 untended,
// 1 tended, 2 ripe (derived), 3 harvested.
function plotDisplayState(entry, atTick, ripenTicks) {
  if (!entry) return 0;
  if (entry.st === 1 && atTick >= entry.tendTick + ripenTicks) return 2;
  return entry.st;
}

function playReplay(lr, tierIdx, opts = {}) {
  const track = opts.track || TRACKS[tierIdx];
  const { snapshots, rpsByTick } = decodeReplay(lr, track);
  R = {
    lr, track, tierIdx, training: !!opts.training || lr.training, balBefore: opts.balBefore,
    ghost: !!opts.ghost, daily: !!opts.daily, community: !!opts.community, pvp: !!opts.pvp,
    exhibition: !!opts.exhibition,
    world: opts.world || null,   // ui/campaign.js replays: { title, onDone(R) }
    snapshots, rpsByTick, meta: carMeta(tierIdx, !!opts.training || lr.training, opts),
    crateAlive: buildCrateAliveSet(track),
    // L2 race-local overlays (all empty / all-false on legacy tracks -> byte-exact
    // legacy render). itemAlive + carrying drive CARRY; plotState drives the harvest
    // PLOT state machine; ripenTicks is the race's EFFECTIVE TIMER from the
    // RaceReplay event (DEFAULT_RIPEN_TICKS fallback for pre-2026-09-27 logs).
    // modeFlags (bit0 carry, bit1 ram, bit2 draft): explicit when nonzero, so
    // carryMode/ramMode are true/false; 0 = legacy log or a plain race -> null,
    // meaning "no explicit flag, fall back to the tile/shove-signature inference".
    // PER-CAR ITEMS (engine 2026-09-30): each car races its own copy of the
    // items (ACTOR credit — every shipped carry world), so each car gets its own
    // alive set; the board renders car 0's (the player's) copy.
    itemAliveCar: Array.from({ length: lr.numCars }, () => buildItemAliveSet(track)),
    get itemAlive() { return this.itemAliveCar[0]; },
    plotState: buildPlotState(track),
    carrying: new Array(lr.numCars).fill(false),
    ripenTicks: lr.ripenTicks || DEFAULT_RIPEN_TICKS,
    modeFlags: lr.modeFlags || 0,
    carryMode: lr.modeFlags ? !!(lr.modeFlags & 1) : null,
    ramMode: lr.modeFlags ? !!(lr.modeFlags & 2) : null,
    draftMode: lr.modeFlags ? !!(lr.modeFlags & 4) : null,
    t: -2.2, tickMs: SPEEDS[0][1], speedIdx: 0, playing: true, done: false,
    processed: 0, overlay: false, confetti: [], fx: [], trail: [], countdown: 3, lastFrame: performance.now(),
    finishAnnounced: new Set(), resultShown: false,
  };
  renderRacePanel();
  switchTab('race');
  // brain-progress panel rides training replays only; league/ghost races clear it
  const tp = $('trainProg');
  if (tp) tp.style.display = (R.training && lastTrainSession) ? '' : 'none';
  renderIqVisuals();   // the gauge/chart lens follows the replay type
  // green-arrow coach mark rides the FIRST real training replay (never the demo exhibition)
  if (opts.training && !opts.exhibition) tutTrainCallout();
  const meta = TIER_META[tierIdx];
  if (R.world) {
    feedLine(R.world.intro || `${esc(R.world.title)}: ${b(0)} on the course.`, 'hot');
    scheduleRaceFrame();
    return;
  }
  if (R.exhibition) {
    feedLine(`🎬 <b>Exhibition</b>: ${b(0)} vs ${b(1)} on the ${meta.name}. No stakes, just two rookies figuring out the maze.`, 'hot');
    scheduleRaceFrame();
    return;
  }
  if (R.ghost || R.daily || R.pvp) {
    feedLine(R.pvp
      ? `⚔️ <b>PvP Duel</b>: ${b(0)} vs ${b(1)}, winner takes the stake.`
      : R.daily
      ? `📅 <b>Daily Maze</b>: a fresh on-chain maze, same for everyone today. ${b(0)} vs ${b(1)}.`
      : `👻 <b>Ghost challenge</b>: ${b(0)} vs ${b(1)}, head to head, stake on the line.`, 'hot');
    scheduleRaceFrame();
    return;
  }
  feedLine(R.training
    ? `Practice replay: ${b(0)} vs the ${meta.name} maze. No pressure, just learning.`
    : `Lights out at the <b>${meta.name}</b>! ${b(0)} races ${meta.rivals.map((r, j) => b(1 + j)).join(', ')}. Hands off the wheel!`, 'hot');
  scheduleRaceFrame();
}
function b(idx) { const m = R.meta[idx]; return `<b style="color:${m.color}">${esc(m.name)}</b>`; }

function renderRacePanel() {
  $('racePanel').innerHTML = `
    <div id="raceWrap">
      <div class="card" id="raceCanvasBox">
        <div class="raceTop">
          <span class="title" id="raceTitle"></span>
          <span class="tickinfo" id="tickInfo"></span>
          <div class="speedBtns">
            <button class="overlayToggle" id="overlayBtn" title="Show what the brain would do on every tile">🧠 instincts</button>
            ${SPEEDS.map((s, i) => `<button data-sp="${i}" class="${i === 0 ? 'on' : ''}">${s[0]}×</button>`).join('')}
            <button id="skipBtn">⏭ skip</button>
          </div>
        </div>
        <canvas id="raceCanvas"></canvas>
        <div class="policyLegend" id="policyLegend" style="display:none"></div>
        <div class="tileLegend" id="tileLegend" style="display:none"></div>
      </div>
      <div style="display:grid;gap:14px;align-content:start">
        <div class="card" id="posTower"></div>
        <div class="card" id="feed"></div>
      </div>
    </div>`;
  document.querySelectorAll('[data-sp]').forEach(btn => btn.onclick = () => {
    R.speedIdx = +btn.dataset.sp; R.tickMs = SPEEDS[R.speedIdx][1];
    document.querySelectorAll('[data-sp]').forEach(x => x.classList.toggle('on', +x.dataset.sp === R.speedIdx));
    SND.click();
  });
  $('skipBtn').onclick = () => { if (R && !R.done) { R.t = R.lr.ticks; R.skipped = true; } };
  $('overlayBtn').onclick = () => {
    R.overlay = !R.overlay; $('overlayBtn').classList.toggle('on', R.overlay);
    // Tutorial: the coach mark says "the green arrows are what it just learned" —
    // pulse them on reveal so the eye lands on the right thing.
    if (R.overlay && window.TUT && TUT.active) R.overlayPulse = performance.now();
    renderPolicyLegend();
    SND.click();
  };
  renderPolicyLegend();
  renderTileLegend();
  const meta = TIER_META[R.tierIdx];
  $('raceTitle').textContent = R.world ? R.world.title : R.community ? '🔧 Community Circuit' : R.daily ? '📅 Daily Maze'
    : R.pvp ? '⚔️ PvP Duel'
    : R.ghost ? '👻 Ghost Challenge'
    : `${meta.icon} ${R.training ? 'Practice · ' : ''}${meta.name}`;
  const cv = $('raceCanvas');
  const ts = Math.max(24, Math.min(Math.floor(760 / R.track.w), Math.floor(560 / R.track.h), 56));
  cv.width = R.track.w * ts; cv.height = R.track.h * ts; cv.dataset.ts = ts;
  // optional 3D view (ui/render3d.js): adds the 2D/3D toggle; pure view of R
  if (window.Render3D) window.Render3D.mount(R);
}

function rankOrder(snap) {
  const idx = snap.map((c, i) => i);
  const fin = idx.filter(i => snap[i].finished);
  const un = idx.filter(i => !snap[i].finished).sort((a, c) => snap[c].progress - snap[a].progress);
  // finished cars keep engine rank order when available at end; mid-race sort by nothing better than order of finishing tick (approx: keep index order)
  return fin.concat(un);
}

function raceFrame(now) {
  if (!R) return;
  const dt = Math.min(100, now - R.lastFrame);
  R.lastFrame = now;
  if (R.playing && !R.done) {
    R.t += dt / R.tickMs;
    if (R.t < 0) {
      const c = Math.ceil(-R.t);
      if (c !== R.countdown && c >= 1) { R.countdown = c; SND.count(); }
    } else if (R.countdown !== 0) { R.countdown = 0; SND.go(); }
    while (R.processed < Math.min(Math.floor(R.t), R.lr.ticks)) {
      processTickEvents(R.processed);
      R.processed++;
    }
    if (R.t >= R.lr.ticks) {
      R.t = R.lr.ticks;
      if (!R.done) { R.done = true; onReplayDone(); }
    }
  }
  drawRace();
  updateTower();
  if (R) scheduleRaceFrame();
}

function processTickEvents(i) {
  const prev = R.snapshots[i], next = R.snapshots[i + 1];
  const condensed = R.skipped;
  for (let c = 0; c < next.length; c++) {
    const p = prev[c], nx = next[c];
    if (p.finished) continue;
    if (nx.hitWall && !condensed) {
      if (Math.random() < 0.5) feedLine(pick([`${b(c)} BONKS the wall! 💥`, `${b(c)} kisses the barrier. Ouch.`, `${b(c)}'s bumper files a complaint.`]));
      SND.bonk();
    }
    if (nx.stuck && !p.stuck) { feedLine(pick([`${b(c)} squelches into the goo… 🟣 one beat lost.`, `${b(c)} found the sticky stuff. Gross.`])); if (!condensed) SND.goo(); }
    if (nx.speedTile > 1 && (nx.x !== p.x || nx.y !== p.y)) {
      feedLine(pick([`${b(c)} hits the boost pad. ZOOM! ⚡`, `${b(c)} goes turbo down the straight!`])); if (!condensed) SND.boost();
      if (c === 0 && !R.exhibition && MODST.on('sparks')) spawnSparks(nx.x, nx.y);
    }
    // P2/P3: crate smash (bit3) resolved against the live crate-alive overlay —
    // see resolveCrateSmashCells for why this is best-effort (the replay
    // carries one bit, not the smashed cell). Fires right as the tick's
    // animation completes (this handler runs once R.t crosses tick i+1).
    if (nx.crateSmash) {
      const cells = resolveCrateSmashCells(R.track, R.crateAlive, p, nx);
      for (const cell of cells) {
        if (R.crateAlive.delete(cell)) spawnCrateSmash(cell % R.track.w, Math.floor(cell / R.track.w));
      }
      if (cells.length) {
        feedLine(pick([`${b(c)} smashes a crate! 📦💥`, `${b(c)} busts a crate to splinters.`]));
        if (!condensed) SND.bonk();
      }
    }
    if (nx.lastAction === 8 && (nx.x !== p.x || nx.y !== p.y) && !condensed) {
      feedLine(pick([`${b(c)} hops the hurdle! 🦘`, `${b(c)} clears the barrier clean.`]));
    }
    // L2 step 2b PLOT CONTACT (QRaceEngine.sol:2161 mirror): a car that ENTERS a
    // plot cell (position changed) drives the harvest state machine — untended ->
    // tended (starts the ripen TIMER at this tick), or ripe -> harvested. Read
    // against the state AS OF tick i (plotDisplayState) — the engine's pre-increment
    // s.tick that also stamps plotTendTick — so a plot ripened by an earlier tend is
    // harvested here. Non-blocking (the car keeps the cell). No-op on plot-free
    // tracks (plotState empty), so every legacy replay is byte-exact.
    if (R.plotState.size && (nx.x !== p.x || nx.y !== p.y)) {
      const cell = nx.y * R.track.w + nx.x;
      const entry = R.plotState.get(cell);
      if (entry) {
        const st = plotDisplayState(entry, i, R.ripenTicks);
        if (st === 0) {                                 // P_UNTENDED -> P_TENDED
          entry.st = 1; entry.tendTick = i;
          if (!condensed && Math.random() < 0.5) feedLine(pick([`${b(c)} tills a fresh plot. 🌱`, `${b(c)} works the soil.`]));
        } else if (st === 2) {                          // P_RIPE -> P_HARVESTED
          entry.st = 3;
          spawnHarvestBurst(nx.x, nx.y);
          feedLine(pick([`${b(c)} harvests a ripe plot! 🌾`, `${b(c)} brings in the crop. 🧺`]), 'hot');
          if (!condensed) SND.boost();
        }
      }
    }
    // L2 CARRY CONTACT (QRaceEngine.sol:2191 mirror): drive onto an item tile with
    // EMPTY hands -> auto-pickup (item consumed, v1 no respawn — mirror the crate
    // overlay delete); drive onto a deposit tile while HOLDING -> auto-drop + a
    // deliver flash. Reconstructed purely from the position stream + the item
    // overlay, same "position changed" contact gate as the engine. No-op unless the
    // track authors carry tiles (item/deposit both false on legacy tiles).
    // explicit modeFlags (RaceReplay tail) win; null = legacy log -> tile inference
    if (R.carryMode !== false && (nx.x !== p.x || nx.y !== p.y)) {
      const cell = nx.y * R.track.w + nx.x;
      const tile = R.track.grid[nx.y][nx.x];
      if (!R.carrying[c] && tile.item && R.itemAliveCar[c].has(cell)) {
        R.carrying[c] = true; R.itemAliveCar[c].delete(cell);
        spawnPickupPop(nx.x, nx.y);
        if (!condensed) { feedLine(pick([`${b(c)} scoops up the cargo. 📦`, `${b(c)} grabs the parcel!`])); SND.click(); }
      } else if (R.carrying[c] && tile.deposit) {
        R.carrying[c] = false;
        spawnDeliverFlash(nx.x, nx.y);
        feedLine(pick([`${b(c)} drops the cargo on the belt! ✅`, `${b(c)} makes the delivery. 🎯`]), 'hot');
        if (!condensed) SND.rps();
      }
    }
    // L2 RAM SHOVE (QRaceEngine.sol:2077 mirror, replay-side): the position stream
    // already carries the displaced cells, so the only thing to synthesize is the
    // impact FX. Detection is false-positive-proof against legacy replays: a car
    // ONLY ever moves along its own facing (a move/strafe sets heading to the move
    // dir; a jump keeps heading and advances along it) — so a car whose actual
    // displacement is NOT along DIRS[heading] was moved by an EXTERNAL force, i.e.
    // shoved. A normal convoy-follow (car takes a cell a rival voluntarily vacated)
    // moves the rival along ITS OWN heading, so it never trips this. Self-gating:
    // no shove signature exists on a non-ram replay, so nothing new draws.
    const ddx = nx.x - p.x, ddy = nx.y - p.y;
    if (R.ramMode !== false && (ddx || ddy) && !alongHeading(ddx, ddy, nx.heading)) {
      spawnRamImpact(nx.x, nx.y);
      // the rammer is whoever now sits on this car's old cell (c took B's spot; the
      // shover took c's — find it for the callout, but the FX fires regardless).
      let rammer = -1;
      for (let d = 0; d < next.length; d++) if (d !== c && next[d].x === p.x && next[d].y === p.y) { rammer = d; break; }
      if (!condensed) {
        feedLine(rammer >= 0
          ? pick([`${b(rammer)} RAMS ${b(c)} aside! 💢`, `${b(rammer)} bulldozes ${b(c)} out of the lane!`])
          : pick([`${b(c)} gets shoved off its line! 💢`]), 'hot');
        SND.bonk();
      }
    }
    if (nx.finished && !p.finished && !R.finishAnnounced.has(c)) {
      R.finishAnnounced.add(c);
      feedLine(`${b(c)} crosses the line in <b>${R.lr.steps[c]}</b> steps! 🏁`, c === 0 ? 'win' : 'hot');
      if (!condensed) SND.finish();
      if (c === 0 && !R.training) spawnConfetti();
      else if (!R.training) spawnFinishPuff(nx);   // rivals get a little send-off too
    }
  }
  for (const duel of (R.rpsByTick[i] || [])) {
    feedLine(`Traffic jam! ${b(duel.winner)} and ${b(duel.loser)} throw hands for the corner, and ${b(duel.winner)} wins! ✊✋✌️`, 'hot');
    if (!condensed) SND.rps();
  }
  if (!R.training && i > 0) {
    const rank = (snap) => rankOrder(snap).indexOf(0) + 1;
    const prevR = rank(R.snapshots[i]), curR = rank(R.snapshots[i + 1]);
    if (curR < prevR) feedLine(`${b(0)} slices through, up to <b>P${curR}</b>! 😼`, 'hot');
    else if (curR > prevR && !R.skipped) feedLine(`${b(0)} drops to P${curR}…`);
  }
}

function feedLine(html, cls = '') {
  const f = $('feed'); if (!f) return;
  f.prepend(el(`<div class="line ${cls}">${html}</div>`));
  while (f.children.length > 45) f.lastChild.remove();
}
function updateTower() {
  const tw = $('posTower'); if (!tw || !R) return;
  const i = Math.max(0, Math.min(Math.floor(R.t), R.lr.ticks));
  const snap = R.snapshots[i];
  const order = i >= R.lr.ticks ? [...R.lr.rankIdx] : rankOrder(snap);
  $('tickInfo').textContent = R.t < 0 ? `starting in ${Math.ceil(-R.t)}…` : `tick ${i}/${R.lr.ticks} · on-chain replay`;
  tw.innerHTML = order.map((ci, r) => {
    const c = snap[ci], m = R.meta[ci];
    return `<div class="posRow"><span class="rank">P${r + 1}</span><span class="chip" style="background:${m.color}"></span>
      <span>${esc(m.name)}${c.finished ? ' 🏁' : c.stuck ? ' 🟣' : ''}</span>
      <span class="pr">${c.finished ? R.lr.steps[ci] + ' steps' : 'prog ' + c.progress}</span></div>`;
  }).join('');
}

function drawRace() {
  const cv = $('raceCanvas'); if (!cv || !R) return;
  // 3D view active + rendered this frame → skip the 2D paint (false = draw 2D as usual)
  if (window.Render3D && window.Render3D.frame(R)) return;
  const ctx = cv.getContext('2d');
  const ts = +cv.dataset.ts;
  ctx.clearRect(0, 0, cv.width, cv.height);
  for (let y = 0; y < R.track.h; y++) for (let x = 0; x < R.track.w; x++) {
    const tile = R.track.grid[y][x];
    const px = x * ts, py = y * ts;
    if (tile.wall) {
      ctx.fillStyle = '#232e5c'; ctx.fillRect(px, py, ts, ts);
      ctx.fillStyle = '#2c3a70'; ctx.fillRect(px + 2, py + 2, ts - 4, ts - 8);
    } else if (tile.crate && R.crateAlive.has(y * R.track.w + x)) {
      // P2 CRATE (0xF0), intact: a brown slatted box on road. Smashed crates
      // fall through to the road branch below (the overlay cell was deleted),
      // mirroring the engine's crateIntact semantics — smashed crate = road.
      ctx.fillStyle = (x + y) % 2 ? '#0e1633' : '#101a3a';
      ctx.fillRect(px, py, ts, ts);
      const m = ts * 0.14;
      ctx.fillStyle = '#8a5a2b'; ctx.fillRect(px + m, py + m, ts - 2 * m, ts - 2 * m);
      ctx.strokeStyle = '#5f3d1c'; ctx.lineWidth = Math.max(1.5, ts * 0.05);
      ctx.strokeRect(px + m, py + m, ts - 2 * m, ts - 2 * m);
      ctx.beginPath(); // cross planks
      ctx.moveTo(px + m, py + m); ctx.lineTo(px + ts - m, py + ts - m);
      ctx.moveTo(px + ts - m, py + m); ctx.lineTo(px + m, py + ts - m);
      ctx.stroke();
      ctx.fillStyle = 'rgba(255,220,160,.25)'; // top-edge highlight
      ctx.fillRect(px + m, py + m, ts - 2 * m, Math.max(1.5, ts * 0.07));
    } else if (tile.hurdle) {
      // P3 HURDLE (0xE0): a low bar/fence on road — visibly jumpable, unlike a
      // full wall block. Road base + two posts + a crossbar at mid height.
      ctx.fillStyle = (x + y) % 2 ? '#0e1633' : '#101a3a';
      ctx.fillRect(px, py, ts, ts);
      const pw = Math.max(2, ts * 0.09);
      ctx.fillStyle = '#c9a24d';
      ctx.fillRect(px + ts * 0.16, py + ts * 0.34, pw, ts * 0.42);            // left post
      ctx.fillRect(px + ts * 0.84 - pw, py + ts * 0.34, pw, ts * 0.42);      // right post
      ctx.fillStyle = '#e6c268';
      ctx.fillRect(px + ts * 0.12, py + ts * 0.38, ts * 0.76, Math.max(2, ts * 0.11)); // crossbar
      ctx.fillStyle = 'rgba(230,194,104,.28)';                               // second, lower rail
      ctx.fillRect(px + ts * 0.12, py + ts * 0.6, ts * 0.76, Math.max(1.5, ts * 0.07));
    } else if (tile.plot) {
      // L2 step 2b PLOT (0xD0): the harvest CONTACT tile. Four visual states,
      // reconstructed from the position stream (processTickEvents) with RIPE derived
      // lazily here (plotDisplayState) exactly as the engine derives it — a soil
      // patch, dark tilled, green crop, or cut stubble. Road base first, so a
      // plot is visibly a drive-onto tile, never a barrier.
      ctx.fillStyle = (x + y) % 2 ? '#0e1633' : '#101a3a';
      ctx.fillRect(px, py, ts, ts);
      const pst = plotDisplayState(R.plotState.get(y * R.track.w + x), Math.max(0, Math.floor(R.t)), R.ripenTicks);
      const inset = ts * 0.14, iw = ts - 2 * inset;
      if (pst === 0) {          // untended — dry soil patch
        ctx.fillStyle = '#5a4326'; ctx.fillRect(px + inset, py + inset, iw, iw);
        ctx.fillStyle = 'rgba(120,92,52,.6)';
        for (const fy of [0.34, 0.52, 0.7]) ctx.fillRect(px + inset, py + ts * fy, iw, Math.max(1, ts * 0.03));
      } else if (pst === 1) {   // tended — dark tilled furrows
        ctx.fillStyle = '#3a2c18'; ctx.fillRect(px + inset, py + inset, iw, iw);
        ctx.strokeStyle = 'rgba(90,70,40,.8)'; ctx.lineWidth = Math.max(1, ts * 0.04);
        for (const fy of [0.32, 0.5, 0.68]) { ctx.beginPath(); ctx.moveTo(px + inset, py + ts * fy); ctx.lineTo(px + ts - inset, py + ts * fy); ctx.stroke(); }
      } else if (pst === 2) {   // ripe — green crop
        ctx.fillStyle = '#2c2010'; ctx.fillRect(px + inset, py + inset, iw, iw);
        ctx.strokeStyle = '#4ecb6a'; ctx.lineWidth = Math.max(1.5, ts * 0.055); ctx.lineCap = 'round';
        for (const sx of [0.34, 0.5, 0.66]) {
          const bx = px + ts * sx;
          ctx.beginPath(); ctx.moveTo(bx, py + ts * 0.74); ctx.lineTo(bx, py + ts * 0.4); ctx.stroke();
        }
        ctx.fillStyle = '#7ff0a0';
        for (const sx of [0.34, 0.5, 0.66]) { ctx.beginPath(); ctx.arc(px + ts * sx, py + ts * 0.38, ts * 0.07, 0, 7); ctx.fill(); }
      } else {                  // harvested — cut stubble
        ctx.fillStyle = '#4a3a22'; ctx.fillRect(px + inset, py + inset, iw, iw);
        ctx.strokeStyle = 'rgba(180,150,90,.7)'; ctx.lineWidth = Math.max(1, ts * 0.035); ctx.lineCap = 'round';
        for (const sx of [0.36, 0.5, 0.64]) { ctx.beginPath(); ctx.moveTo(px + ts * sx, py + ts * 0.7); ctx.lineTo(px + ts * sx, py + ts * 0.6); ctx.stroke(); }
      }
    } else if (tile.item) {
      // L2 CARRY item (0x90 PICKUP_ITEM): a small pickup glyph on road, removed
      // from R.itemAlive on pickup (carry reconstruction) so a collected item
      // vanishes and the cell reads as plain road — mirrors the crate-alive overlay.
      ctx.fillStyle = (x + y) % 2 ? '#0e1633' : '#101a3a';
      ctx.fillRect(px, py, ts, ts);
      if (R.itemAlive.has(y * R.track.w + x)) {
        const cx0 = px + ts / 2, cy0 = py + ts / 2, s = ts * 0.2;
        const bob = Math.sin(performance.now() / 300 + x + y) * ts * 0.04;
        ctx.save();
        ctx.shadowColor = 'rgba(89,213,255,.8)'; ctx.shadowBlur = ts * 0.25;
        ctx.fillStyle = '#ffd23a';
        ctx.beginPath(); ctx.roundRect(cx0 - s, cy0 - s + bob, s * 2, s * 2, s * 0.4); ctx.fill();
        ctx.restore();
        ctx.strokeStyle = 'rgba(120,80,20,.9)'; ctx.lineWidth = Math.max(1, ts * 0.03);
        ctx.beginPath(); ctx.moveTo(cx0 - s, cy0 + bob); ctx.lineTo(cx0 + s, cy0 + bob);
        ctx.moveTo(cx0, cy0 - s + bob); ctx.lineTo(cx0, cy0 + s + bob); ctx.stroke();
      }
    } else if (tile.deposit) {
      // L2 CARRY deposit (0xA0 BELT): the DEPOSIT-ON-ROUTE drop pad. Persistent
      // marked target; a delivery fires spawnDeliverFlash on it (carry reconstruction).
      ctx.fillStyle = (x + y) % 2 ? '#0e1633' : '#101a3a';
      ctx.fillRect(px, py, ts, ts);
      const cx0 = px + ts / 2, cy0 = py + ts / 2;
      ctx.fillStyle = 'rgba(78,240,178,.14)'; ctx.fillRect(px + ts * 0.1, py + ts * 0.1, ts * 0.8, ts * 0.8);
      ctx.strokeStyle = '#4ef0b2'; ctx.lineWidth = Math.max(1.5, ts * 0.05);
      ctx.strokeRect(px + ts * 0.16, py + ts * 0.16, ts * 0.68, ts * 0.68);
      ctx.beginPath(); ctx.arc(cx0, cy0, ts * 0.14, 0, 7); ctx.stroke();
      ctx.fillStyle = '#4ef0b2';
      ctx.beginPath(); ctx.moveTo(cx0, cy0 - ts * 0.28); ctx.lineTo(cx0 - ts * 0.09, cy0 - ts * 0.14); ctx.lineTo(cx0 + ts * 0.09, cy0 - ts * 0.14); ctx.fill(); // down arrow
    } else if (tile.reserved && RESERVED_TINT[tile.rbyte]) {
      // L2 step 4 RESERVED CLASS (TileTable 0x50..0xC0, low nibble 0, minus the
      // item/deposit bytes handled above): a launch-enabled but not-yet-built creator
      // class. It PLAYS as inert road (speed road-clamped, non-blocking) but must not
      // render as invisible black — a subtle per-class tint + faint glyph so authored
      // future content is legible. Purely cosmetic; no state, no gameplay effect.
      const rt = RESERVED_TINT[tile.rbyte];
      ctx.fillStyle = (x + y) % 2 ? '#0e1633' : '#101a3a';
      ctx.fillRect(px, py, ts, ts);
      ctx.save();
      ctx.globalAlpha = 0.16; ctx.fillStyle = rt.c;
      ctx.fillRect(px + ts * 0.12, py + ts * 0.12, ts * 0.76, ts * 0.76);
      ctx.globalAlpha = 0.5; ctx.strokeStyle = rt.c; ctx.lineWidth = Math.max(1, ts * 0.03);
      ctx.setLineDash([ts * 0.1, ts * 0.08]);
      ctx.strokeRect(px + ts * 0.14, py + ts * 0.14, ts * 0.72, ts * 0.72);
      ctx.setLineDash([]);
      ctx.globalAlpha = 0.55; ctx.fillStyle = rt.c;
      ctx.font = `${Math.round(ts * 0.34)}px sans-serif`; ctx.textAlign = 'center';
      ctx.fillText(rt.label, px + ts / 2, py + ts * 0.62);
      ctx.textAlign = 'left';
      ctx.restore();
    } else {
      ctx.fillStyle = (x + y) % 2 ? '#0e1633' : '#101a3a';
      ctx.fillRect(px, py, ts, ts);
      if (tile.start) { ctx.fillStyle = 'rgba(78,240,178,.16)'; ctx.fillRect(px, py, ts, ts); ctx.fillStyle = '#4ef0b2'; ctx.fillRect(px, py + ts - 4, ts, 3); }
      if (tile.finish) {
        const s = ts / 4;
        for (let a = 0; a < 4; a++) for (let bq = 0; bq < 4; bq++) {
          ctx.fillStyle = (a + bq) % 2 ? '#e8ecf8' : '#11182f';
          ctx.fillRect(px + a * s, py + bq * s, s, s);
        }
      }
      if (tile.sticky) {
        ctx.fillStyle = 'rgba(180,139,255,.8)';
        ctx.beginPath(); ctx.ellipse(px + ts / 2, py + ts / 2, ts * 0.34, ts * 0.26, 0.4, 0, 7); ctx.fill();
        ctx.fillStyle = 'rgba(220,200,255,.5)';
        ctx.beginPath(); ctx.arc(px + ts * 0.38, py + ts * 0.42, ts * 0.07, 0, 7); ctx.fill();
      }
      if (tile.speed > 1) {
        ctx.strokeStyle = '#59d5ff'; ctx.lineWidth = 2.5; ctx.lineCap = 'round';
        for (const off of [-0.16, 0.1]) {
          ctx.beginPath();
          ctx.moveTo(px + ts * (0.3 + off), py + ts * 0.32);
          ctx.lineTo(px + ts * (0.52 + off), py + ts * 0.5);
          ctx.lineTo(px + ts * (0.3 + off), py + ts * 0.68);
          ctx.stroke();
        }
      }
    }
  }
  if (R.overlay) drawPolicyOverlay(ctx, ts);
  const i = Math.max(0, Math.min(Math.floor(R.t), R.lr.ticks - 1));
  const frac = R.t < 0 ? 0 : Math.min(1, R.t - i);
  const a = R.snapshots[Math.max(0, R.t < 0 ? 0 : i)];
  const nb = R.snapshots[Math.max(0, Math.min(R.t < 0 ? 0 : i + 1, R.lr.ticks))];
  for (let ci = a.length - 1; ci >= 0; ci--) {
    const c0 = a[ci], c1 = nb[ci];
    const m = R.meta[ci];
    const ease = frac < 0.5 ? 2 * frac * frac : 1 - Math.pow(-2 * frac + 2, 2) / 2;
    let px = c0.x + (c1.x - c0.x) * ease;
    let py = c0.y + (c1.y - c0.y) * ease;
    // P3: DIRS[lastAction] is only a direction for actions 0-3; strafe-fire
    // (4-7) and JUMP (8) would index past it. `heading` is the reconstructed
    // facing (decodeReplay) and is always 0-3 — use it for every orientation.
    if (c1.hitWall && c0.x === c1.x && c0.y === c1.y) {
      const d = DIRS[c1.heading] || [0, 0];
      const sh = Math.sin(frac * Math.PI) * 0.22;
      px += d[0] * sh; py += d[1] * sh;
    }
    // P3 JUMP (action 8): a 2-cell hop over the hurdle — arc the sprite up
    // (screen-space lift + a slight scale swell) across the tween instead of
    // sliding flat through the barrier.
    const jumping = c1.lastAction === 8 && (c0.x !== c1.x || c0.y !== c1.y);
    const hop = jumping ? Math.sin(Math.min(1, Math.max(0, frac)) * Math.PI) : 0;
    const cx = (px + 0.5) * ts, cy = (py + 0.5) * ts - hop * ts * 0.45;
    const dir = DIRS[c1.heading] || [1, 0];
    const r = ts * 0.36 * (1 + hop * 0.22);
    const moving = c0.x !== c1.x || c0.y !== c1.y;
    const isPlayer = ci === 0 && !R.exhibition;
    const liv = isPlayer ? LIVERY.get() : null;
    const live = R.t > 0 && !(c0.finished && c1.finished);
    // baseline polish: every live car kicks a little maze dust
    if (moving && live && Math.random() < 0.2) fxPush({ kind: 'dust',
      x: cx - dir[0] * r, y: cy + r * 0.5, vx: -dir[0] * 0.4 + (Math.random() - 0.5) * 0.3,
      vy: -0.2 * Math.random(), size: 1.5 + Math.random() * 2, life: 0.5 });
    // earned hardware — emitters (player car only)
    if (isPlayer && live) {
      if ((MODST.on('trail') || MODST.on('phantom')) && moving) {
        R.trail.push({ x: cx, y: cy, life: 1 });
        if (R.trail.length > 30) R.trail.shift();
      }
      if (MODST.on('flames') && moving && Math.random() < 0.75) {
        fxPush({ kind: 'flame', hot: MODST.on('afterburner'),
          x: cx - dir[0] * r * 1.15, y: cy - dir[1] * r * 1.15,
          vx: -dir[0] * (0.8 + Math.random()) + (Math.random() - 0.5) * 0.4,
          vy: -dir[1] * (0.8 + Math.random()) - 0.25 - Math.random() * 0.4,
          size: r * (0.16 + Math.random() * 0.2), life: 0.55 + Math.random() * 0.2 });
      }
    }
    // P3 strafe-fire (actions 4-7): the engine resolves the shot from the
    // PRE-move cell along the PRE-move heading (fireHeading, reconstructed in
    // decodeReplay) BEFORE the car turns and strafes — so the beam anchors at
    // c0's cell, not the tweened sprite. Rendered for the first half of the
    // tick tween, fading out; a muzzle flash rides the beam root. Beam length
    // is cosmetic (SHOOT_RANGE is 3 but the smashed crate flashes separately
    // via spawnCrateSmash, so the beam doesn't need to measure the hit).
    if (c1.fireHeading != null && frac < 0.5 && R.t > 0) {
      const fd = DIRS[c1.fireHeading];
      const fx0 = (c0.x + 0.5) * ts, fy0 = (c0.y + 0.5) * ts;
      const fade = 1 - frac * 2;
      ctx.save();
      ctx.globalAlpha = 0.85 * fade;
      ctx.strokeStyle = '#ffc94d'; ctx.lineWidth = Math.max(2, ts * 0.09); ctx.lineCap = 'round';
      ctx.beginPath();
      ctx.moveTo(fx0 + fd[0] * r * 0.9, fy0 + fd[1] * r * 0.9);
      ctx.lineTo(fx0 + fd[0] * ts * 2.4, fy0 + fd[1] * ts * 2.4);
      ctx.stroke();
      ctx.globalAlpha = fade;
      ctx.fillStyle = '#fff2c9';
      ctx.beginPath(); ctx.arc(fx0 + fd[0] * r, fy0 + fd[1] * r, ts * 0.1 + frac * ts * 0.12, 0, 7); ctx.fill();
      ctx.restore();
    }
    ctx.save();
    const baseAlpha = (c0.finished && c1.finished) ? 0.45 : 1;
    ctx.globalAlpha = baseAlpha;
    if (c1.stuck) { ctx.translate(cx, cy); ctx.rotate(Math.sin(R.t * 9) * 0.2); ctx.translate(-cx, -cy); }
    // earned hardware — under-car layers
    if (isPlayer) {
      for (const tp of R.trail) tp.life -= 0.022;
      R.trail = R.trail.filter(tp => tp.life > 0);
      if (MODST.on('trail')) {
        ctx.fillStyle = (liv && liv.accent) || m.color;
        for (const tp of R.trail) {
          ctx.globalAlpha = tp.life * 0.3 * baseAlpha;
          ctx.beginPath(); ctx.arc(tp.x, tp.y, r * 0.3 * tp.life + 1.5, 0, 7); ctx.fill();
        }
      }
      if (MODST.on('phantom')) {
        ctx.fillStyle = '#cfd6ff';
        for (const [back, alp] of [[7, 0.2], [14, 0.09]]) {
          const tp = R.trail[R.trail.length - 1 - back];
          if (!tp) continue;
          ctx.globalAlpha = alp * baseAlpha;
          ctx.beginPath(); ctx.roundRect(tp.x - r, tp.y - r * 0.85, r * 2, r * 1.7, r * 0.55); ctx.fill();
        }
      }
      if (MODST.on('glow')) {
        ctx.globalAlpha = (0.45 + Math.sin(performance.now() / 280) * 0.18) * baseAlpha;
        ctx.fillStyle = (liv && liv.glow) || '#b48bff';
        ctx.beginPath(); ctx.ellipse(cx, cy + r * 0.8, r * 1.3, r * 0.5, 0, 0, 7); ctx.fill();
      }
      ctx.globalAlpha = baseAlpha;
    }
    // drop shadow stays on the GROUND during a jump (gy = un-lifted center),
    // shrinking as the car rises — that's what sells the hop as height.
    const gy = cy + hop * ts * 0.45;
    ctx.fillStyle = 'rgba(0,0,0,.4)';
    ctx.beginPath(); ctx.ellipse(cx, gy + r * 0.75, r * 0.9 * (1 - hop * 0.35), r * 0.32 * (1 - hop * 0.35), 0, 0, 7); ctx.fill();
    if (isPlayer && MODST.on('aura')) { ctx.shadowColor = 'rgba(255,201,77,0.9)'; ctx.shadowBlur = r * 0.9; }
    ctx.fillStyle = m.color;
    ctx.beginPath(); ctx.roundRect(cx - r, cy - r * 0.85, r * 2, r * 1.7, r * 0.55); ctx.fill();
    ctx.shadowBlur = 0;
    // player-made wrap: their uploaded picture, clipped to the body
    const skin = isPlayer ? liverySkinImg(liv) : null;
    if (skin) {
      ctx.save();
      ctx.beginPath(); ctx.roundRect(cx - r, cy - r * 0.85, r * 2, r * 1.7, r * 0.55); ctx.clip();
      ctx.drawImage(skin, cx - r, cy - r * 0.85, r * 2, r * 1.7);
      ctx.restore();
    }
    // earned hardware — body decals
    if (isPlayer && MODST.on('stripes')) {
      const sw = r * 0.22;
      ctx.fillStyle = (liv && liv.accent) || '#f8fafc';
      ctx.globalAlpha = 0.85 * baseAlpha;
      ctx.fillRect(cx - sw * 1.5, cy - r * 0.8, sw, r * 1.6);
      ctx.fillRect(cx + sw * 0.5, cy - r * 0.8, sw, r * 1.6);
      ctx.globalAlpha = baseAlpha;
    }
    if (isPlayer && MODST.on('wax')) {
      ctx.globalAlpha = 0.35 * baseAlpha;
      ctx.fillStyle = '#fff';
      ctx.beginPath(); ctx.roundRect(cx - r * 0.72, cy - r * 0.7, r * 0.5, r * 0.32, r * 0.16); ctx.fill();
      ctx.globalAlpha = baseAlpha;
    }
    const ox = dir[0] * r * 0.18, oy = dir[1] * r * 0.18;
    ctx.fillStyle = '#fff';
    for (const exo of [-0.38, 0.38]) { ctx.beginPath(); ctx.arc(cx + exo * r + ox, cy - r * 0.15 + oy, r * 0.26, 0, 7); ctx.fill(); }
    ctx.fillStyle = '#0b1020';
    for (const exo of [-0.38, 0.38]) { ctx.beginPath(); ctx.arc(cx + exo * r + ox * 1.7, cy - r * 0.15 + oy * 1.7, r * 0.12, 0, 7); ctx.fill(); }
    if (isPlayer && MODST.on('shine') && !c0.finished) {
      const tphase = performance.now() / 900;
      if (Math.floor(tphase) % 2 === 0) {
        ctx.globalAlpha = Math.abs(Math.sin(tphase * Math.PI)) * baseAlpha;
        ctx.fillStyle = '#fff'; ctx.font = `${Math.round(ts * 0.3)}px sans-serif`;
        ctx.fillText('✦', cx + Math.sin(tphase * 2.1) * r * 0.55, cy - r * 0.25);
      }
      ctx.globalAlpha = baseAlpha;
    }
    if (c1.stuck) { ctx.font = `${Math.round(ts * 0.4)}px sans-serif`; ctx.fillText('💫', cx + r * 0.4, cy - r); }
    if (c0.finished) { ctx.font = `${Math.round(ts * 0.4)}px sans-serif`; ctx.fillText('🏁', cx - r * 0.3, cy - r * 1.05); }
    // L2 CARRY: a carried-item marker rides above the car while holding (carry
    // reconstruction toggles R.carrying[ci] on pickup/deposit). Empty on legacy /
    // non-carry replays, so nothing new draws there.
    if (R.carrying && R.carrying[ci]) {
      const my = cy - r * 1.1 - hop * ts * 0.1, ms = r * 0.4;
      ctx.save();
      ctx.shadowColor = 'rgba(255,210,58,.8)'; ctx.shadowBlur = r * 0.5;
      ctx.fillStyle = '#ffd23a';
      ctx.beginPath(); ctx.roundRect(cx - ms, my - ms, ms * 2, ms * 2, ms * 0.4); ctx.fill();
      ctx.restore();
      ctx.strokeStyle = 'rgba(120,80,20,.9)'; ctx.lineWidth = Math.max(1, ts * 0.025);
      ctx.beginPath(); ctx.moveTo(cx - ms, my); ctx.lineTo(cx + ms, my);
      ctx.moveTo(cx, my - ms); ctx.lineTo(cx, my + ms); ctx.stroke();
    }
    ctx.restore();
  }
  // FX pool: integrate, draw, prune (flames rise & shrink, sparks streak, dust drifts)
  if (R.fx && R.fx.length) {
    for (const p of R.fx) {
      p.x += p.vx; p.y += p.vy; p.life -= 0.03;
      if (p.kind === 'flame') {
        p.vy -= 0.02; p.size *= 0.94;
        ctx.globalAlpha = Math.max(0, p.life);
        ctx.fillStyle = p.hot ? (p.life > 0.3 ? '#59d5ff' : '#b7e6ff') : (p.life > 0.3 ? '#ffc94d' : '#ff6b3a');
        ctx.beginPath(); ctx.arc(p.x, p.y, Math.max(0.5, p.size), 0, 7); ctx.fill();
      } else if (p.kind === 'spark') {
        p.vy += 0.05;
        ctx.globalAlpha = Math.max(0, p.life);
        ctx.strokeStyle = '#eaf6ff'; ctx.lineWidth = 1.5;
        ctx.beginPath(); ctx.moveTo(p.x, p.y); ctx.lineTo(p.x - p.vx * 2.5, p.y - p.vy * 2.5); ctx.stroke();
      } else if (p.kind === 'splinter') {
        // P2 crate-smash debris (reused by L2 harvest with green shards): tumbling
        // shards under gravity.
        p.vy += 0.08; p.rot += p.vr;
        ctx.globalAlpha = Math.max(0, p.life);
        ctx.save(); ctx.translate(p.x, p.y); ctx.rotate(p.rot);
        ctx.fillStyle = p.c; ctx.fillRect(-p.size, -p.size * 0.35, p.size * 2, p.size * 0.7);
        ctx.restore();
      } else if (p.kind === 'ring') {
        // L2 CARRY deliver + RAM impact: an expanding, fading ring.
        p.size += p.grow;
        ctx.globalAlpha = Math.max(0, p.life);
        ctx.strokeStyle = p.c; ctx.lineWidth = Math.max(1, p.lw || 2);
        ctx.beginPath(); ctx.arc(p.x, p.y, Math.max(0.5, p.size), 0, 7); ctx.stroke();
      } else {
        ctx.globalAlpha = Math.max(0, p.life) * 0.45;
        ctx.fillStyle = '#c8cde6';
        ctx.beginPath(); ctx.arc(p.x, p.y, p.size, 0, 7); ctx.fill();
      }
    }
    ctx.globalAlpha = 1;
    R.fx = R.fx.filter(p => p.life > 0);
  }
  if (R.t < 0) {
    ctx.fillStyle = 'rgba(5,8,20,.55)'; ctx.fillRect(0, 0, cv.width, cv.height);
    ctx.fillStyle = '#ffc94d'; ctx.font = `800 ${ts * 1.6}px sans-serif`; ctx.textAlign = 'center';
    ctx.fillText(String(Math.ceil(-R.t)), cv.width / 2, cv.height / 2 + ts * 0.5);
    ctx.textAlign = 'left';
  } else if (R.t < 0.6 && R.playing) {
    ctx.fillStyle = '#4ef0b2'; ctx.font = `800 ${ts * 1.3}px sans-serif`; ctx.textAlign = 'center';
    ctx.globalAlpha = 1 - R.t / 0.6;
    ctx.fillText('GO!', cv.width / 2, cv.height / 2 + ts * 0.4);
    ctx.globalAlpha = 1; ctx.textAlign = 'left';
  }
  if (R.confetti.length) {
    for (const p of R.confetti) {
      p.x += p.vx; p.y += p.vy; p.vy += 0.12; p.rot += p.vr; p.life -= 0.008;
      ctx.save(); ctx.translate(p.x, p.y); ctx.rotate(p.rot);
      ctx.globalAlpha = Math.max(0, p.life);
      ctx.fillStyle = p.c; ctx.fillRect(-3, -5, 6, 10);
      ctx.restore();
    }
    R.confetti = R.confetti.filter(p => p.life > 0 && p.y < cv.height + 20);
  }
}
function drawPolicyOverlay(ctx, ts) {
  const arrows = ['↑', '↓', '←', '→'];
  // Tutorial reveal: for ~2.2s after the 🧠 policy tap the arrows breathe —
  // three brightness/size swells that decay to the normal overlay.
  let pulse = 0;
  if (R.overlayPulse) {
    const t = (performance.now() - R.overlayPulse) / 2200;
    if (t >= 1) R.overlayPulse = 0;
    else pulse = Math.abs(Math.sin(t * Math.PI * 3)) * (1 - t);
  }
  const lk = NNBRAIN ? NNBRAIN.kind : 0;   // brain swapped mid-replay (refreshBrain) -> re-key the legend
  if (R.legendKind !== lk) { R.legendKind = lk; renderPolicyLegend(); }
  if (NNBRAIN) return drawNNPolicyOverlay(ctx, ts, pulse);
  ctx.font = `700 ${Math.round(ts * (0.42 + pulse * 0.16))}px sans-serif`;
  ctx.textAlign = 'center';
  if (pulse) { ctx.shadowColor = 'rgba(78,240,178,0.9)'; ctx.shadowBlur = Math.round(12 * pulse); }
  for (let y = 0; y < R.track.h; y++) for (let x = 0; x < R.track.w; x++) {
    if (R.track.grid[y][x].wall) continue;
    const q = BRAIN.get(obsHashJS(R.track, x, y));
    if (!q) continue;
    let best = 0;
    for (let k = 1; k < 4; k++) if (q[k] > q[best]) best = k;
    const conf = Math.max(0, Math.min(1, q[best] / 127));
    ctx.fillStyle = `rgba(78,240,178,${Math.min(1, 0.25 + conf * 0.65 + pulse * 0.5)})`;
    ctx.fillText(arrows[best], (x + 0.5) * ts, (y + 0.68) * ts);
  }
  ctx.shadowBlur = 0;
  ctx.textAlign = 'left';
}
/// NN pets: per-cell policy HEATMAP (value = the forward pass's raw max-Q over
/// the 4 movement columns, normalized across this track's cells; arrow = the
/// movement argmax, opacity = its quantized margin over the runner-up). Kinds
/// 3/4 also badge cells whose overall best action is a verb. The cell grid is
/// computed once per (track, brain) and reused every frame; drawn with the same
/// (ctx, ts) contract so render3d's floor texture picks it up unchanged.
const NN_VERB_GLYPH = { 4: '✦', 5: '✦', 6: '✦', 7: '✦', 8: '⤒', 9: '↯' };
function nnHeatGrid() {
  if (R.nnHeat && R.nnHeat.track === R.track && R.nnHeat.nn === NNBRAIN) return R.nnHeat;
  const cells = [];
  let lo = Infinity, hi = -Infinity;
  for (let y = 0; y < R.track.h; y++) for (let x = 0; x < R.track.w; x++) {
    if (R.track.grid[y][x].wall) continue;
    const c = nnCell(NNBRAIN, obsHashJS(R.track, x, y));
    cells.push({ x, y, c });
    if (c.value < lo) lo = c.value;
    if (c.value > hi) hi = c.value;
  }
  R.nnHeat = { track: R.track, nn: NNBRAIN, cells, lo, hi };
  return R.nnHeat;
}
function nnHeatColor(t) {   // violet -> mint -> warm amber (sequential, dark-bg legible)
  const stops = [[124, 92, 230], [78, 240, 178], [255, 208, 90]];
  const s = t < 0.5 ? 0 : 1, f = t < 0.5 ? t * 2 : (t - 0.5) * 2;
  const a = stops[s], b = stops[s + 1];
  return `${Math.round(a[0] + (b[0] - a[0]) * f)},${Math.round(a[1] + (b[1] - a[1]) * f)},${Math.round(a[2] + (b[2] - a[2]) * f)}`;
}
function drawNNPolicyOverlay(ctx, ts, pulse) {
  const arrows = ['↑', '↓', '←', '→'];
  const g = nnHeatGrid(), span = g.hi - g.lo;
  ctx.textAlign = 'center';
  for (const { x, y, c } of g.cells) {
    const t = span > 0 ? (c.value - g.lo) / span : 0.5;
    ctx.fillStyle = `rgba(${nnHeatColor(t)},${0.42 + pulse * 0.25})`;
    ctx.fillRect(x * ts + 1, y * ts + 1, ts - 2, ts - 2);
    const conf = Math.max(0, Math.min(1, c.margin / 64));
    ctx.font = `800 ${Math.round(ts * (0.42 + pulse * 0.16))}px sans-serif`;
    ctx.fillStyle = `rgba(245,248,255,${Math.min(1, 0.45 + conf * 0.55 + pulse * 0.4)})`;
    ctx.fillText(arrows[c.best], (x + 0.5) * ts, (y + 0.68) * ts);
    if (c.verb >= 0) {
      ctx.font = `700 ${Math.round(ts * 0.26)}px sans-serif`;
      ctx.fillStyle = 'rgba(255,224,102,.95)';
      ctx.fillText(NN_VERB_GLYPH[c.verb] || '•', (x + 0.8) * ts, (y + 0.32) * ts);
    }
  }
  ctx.textAlign = 'left';
}
/// Race-view legend under the canvas for the 🧠 overlay. Tabular pets keep the
/// original arrows-only reading; NN pets get the heatmap key.
function renderPolicyLegend() {
  const el = $('policyLegend'); if (!el || !R) return;
  if (!R.overlay) { el.style.display = 'none'; return; }
  el.style.display = '';
  if (!NNBRAIN) {
    el.innerHTML = `<span class="plArrow">↑</span> what the brain would do on each tile · brighter = more sure`;
    return;
  }
  const kindName = ['', 'linear', 'neural', 'neural + verbs', 'neural + verbs + dodge'][NNBRAIN.kind] || 'neural';
  el.innerHTML = `<b>🧠 ${kindName} brain</b> · arrow = best move · color = how good it thinks that tile is
    <span class="plRamp" title="Raw max-Q from the forward pass, scaled across this track"><i>low</i><span class="plBar"></span><i>high</i></span>
    ${NNBRAIN.kind >= 3 ? '<span title="Cells where a verb beats every move: ✦ strafe-fire, ⤒ jump, ↯ dodge">✦ ⤒ ↯ = verb wins</span>' : ''}`;
}
/// "Coming soon" key for reserved tile classes present on this track (and a
/// hover tooltip on the canvas cells themselves).
function renderTileLegend() {
  const el = $('tileLegend'); if (!el || !R || !R.track) return;
  const seen = new Set();
  for (const row of R.track.grid) for (const t of row) if (t.reserved && RESERVED_TINT[t.rbyte]) seen.add(t.rbyte);
  if (!seen.size) { el.style.display = 'none'; }
  else {
    el.style.display = '';
    el.innerHTML = `<span class="soonTag">COMING SOON</span> ${[...seen].sort((a, b) => a - b).map(b => {
      const rt = RESERVED_TINT[b];
      return `<span class="soonChip" title="${esc(reservedTip(b))}" style="--c:${rt.c}">${rt.label} ${rt.name}</span>`;
    }).join('')} <span class="soonNote">plays as plain road today</span>`;
  }
  const cv = $('raceCanvas');
  if (cv && seen.size) cv.onmousemove = (ev) => {
    const r = cv.getBoundingClientRect();
    const x = Math.floor((ev.clientX - r.left) / r.width * R.track.w), y = Math.floor((ev.clientY - r.top) / r.height * R.track.h);
    const t = R.track.grid[y] && R.track.grid[y][x];
    cv.title = t && t.reserved && RESERVED_TINT[t.rbyte] ? reservedTip(t.rbyte) : '';
  };
}
function spawnConfetti() {
  const cv = $('raceCanvas');
  const colors = ['#4ef0b2', '#ffc94d', '#59d5ff', '#b48bff', '#ff6b7a', '#f8fafc'];
  for (let i = 0; i < 90; i++) {
    R.confetti.push({ x: Math.random() * cv.width, y: -10 - Math.random() * 60,
      vx: (Math.random() - 0.5) * 1.6, vy: 1 + Math.random() * 2.2,
      rot: Math.random() * 6, vr: (Math.random() - 0.5) * 0.25,
      c: colors[i % colors.length], life: 1 });
  }
}
function onReplayDone() {
  if (window.Render3D) window.Render3D.raceEnd(R);
  if (R.snapshots[R.lr.ticks].some(c => !c.finished)) feedLine('Time! Marshals wave the checkers on the stragglers. ⏱');
  // Demo exhibition has no stakes and no player — hand the newcomer back to the
  // hatch step once the show is over (unless they hatched in the meantime).
  if (R.exhibition) { setTimeout(() => { if (!PET || !PET.exists) showOnboarding(); }, 1200); return; }
  if (R.training) return;
  setTimeout(showRaceResults, 1100);
}
function showRaceResults() {
  if (R && R.world && !R.resultShown) {   // campaign-side replays own their result sheet
    R.resultShown = true;
    if (typeof R.world.onDone === 'function') R.world.onDone(R);
    return;
  }
  if (!R || R.training || R.resultShown) return;
  R.resultShown = true;
  if (R.ghost || R.daily || R.pvp) return showHeadToHeadResult();
  const t = TIERS[R.tierIdx], meta = TIER_META[R.tierIdx];
  const rank = R.lr.subjectRank;
  const won = rank === 0;
  tutEvent('raced', { won });
  questSweep();   // PROG is fresh post-tx — trophy-predicate quests settle here
  const finished = R.lr.finishedFlags[0] === 1;
  // What was ACTUALLY credited: the purse pays purse[0], on a win, once per tier
  // (mirrors PocketGP pursePaid). trophies[tier] === 1 right after a win means
  // this was the first. purse[1..3] exist in config but nothing ever pays them.
  const creditedPurse = won && PROG.trophies[R.tierIdx] === 1 ? t.purse[0] : 0;
  const firstLegendWin = won && R.tierIdx === 4 && PROG.trophies[4] === 1;
  if (won) SND.fanfare(); else if (rank >= 2) SND.sad();
  const podium = [1, 0, 2].map(p => {
    const ci = R.lr.rankIdx[p];
    if (ci === undefined) return '<div class="podStep"></div>';
    const m = R.meta[ci];
    const hts = [64, 88, 46][[1, 0, 2].indexOf(p)];
    const fin = R.lr.finishedFlags[ci] === 1;
    return `<div class="podStep">
      <div class="box" style="height:${hts}px"><span style="width:20px;height:20px;border-radius:6px;background:${m.color};display:block"></span></div>
      <div class="who" style="color:${m.color}">${['🥈', '🥇', '🥉'][[1, 0, 2].indexOf(p)]} ${esc(m.name)}</div>
      <div class="steps">${fin ? R.lr.steps[ci] + ' steps' : 'DNF'}</div>
    </div>`;
  }).join('');
  const headline = won
    ? pick([`${esc(PET.name)} WINS THE ${meta.name.toUpperCase()}!`, `P1! ${esc(PET.name)} is unstoppable!`])
    : rank === 1 ? 'So close! P2!' : rank === 2 ? 'Podium! P3.' : finished ? `P${rank + 1}. We go again.` : `${esc(PET.name)} got lost in the maze… (DNF)`;
  const nextIdx = R.tierIdx + 1;
  const justUnlocked = won && nextIdx < 5 && PROG.trophies[R.tierIdx] === 1;
  const tip = won
    ? (justUnlocked ? `🔓 ${TIER_META[nextIdx].name} is now open!`
      : nextIdx < 5 ? 'Another one on the board.' : 'Champion stuff.')
    : pick(['Tip: races pay Bytes but don\'t teach. Run a training session to sharpen the brain.',
            'Tip: a well-fed runner drives with steadier paws.',
            'Tip: toggle 🧠 instincts during a race to see what the brain believes.']);
  showModal(`
    <h2>${won ? '🏆 ' : ''}${headline}</h2>
    <div class="podium">${podium}</div>
    <div class="rewardLine"><span>Finish</span><b>P${rank + 1}${finished ? ` · ${R.lr.steps[0]} steps` : ' · DNF'}</b></div>
    <div class="rewardLine"><span>Purse</span><b>${
      creditedPurse ? `+${creditedPurse} 🪙`
      : won ? `collected on your first ${meta.name} win (pays once)`
      : `+0 🪙 · P1 takes the ${t.purse[0]} 🪙 purse`
    }</b></div>
    ${t.entry ? `<div class="rewardLine"><span>Entry fee</span><b>−${t.entry} 🪙</b></div>` : ''}
    ${won ? `<div class="rewardLine"><span>Trophy</span><b>🏆 ${meta.name}</b></div>` : ''}
    ${PET.streak >= 2 ? `<div class="rewardLine"><span>Win streak</span><b>🔥 ${PET.streak}</b></div>` : ''}
    <div class="sub" style="margin-top:10px">${tip}</div>
    <div class="modalBtns">
      <button class="btn ghost" id="mAgain">🏎 Race again</button>
      <button class="btn mint" id="mOk">Done</button>
    </div>`);
  renderAll();
  $('mOk').onclick = () => { SND.click(); closeModal(); if (firstLegendWin) setTimeout(showChampion, 250); };
  $('mAgain').onclick = () => { closeModal(); confirmRace(R.tierIdx); };
}
function showHeadToHeadResult() {
  const won = R.lr.subjectRank === 0;
  const finished = R.lr.finishedFlags[0] === 1;
  // Two separate completions: clearing the Daily = finishing its maze (the
  // title below says "cleared"), while out-racing the Ghost — in the Daily or
  // an Arena challenge — is its own quest.
  if (R.daily && finished) questEvent('dailyCleared');
  if ((R.ghost || R.daily) && won) questEvent('ghostBeaten');
  if (R.pvp && won) questEvent('duelWon');
  if (R.community && finished) questEvent('communityCleared');
  if (won) SND.fanfare(); else SND.sad();
  const title = R.community
    ? (won ? '🔧 Cleared the community circuit!' : finished ? '🔧 Finished the community circuit' : '🔧 Lost in a player-built maze')
    : R.pvp
    ? (won ? '⚔️ You won the duel!' : finished ? '⚔️ You lost the duel' : '⚔️ Lost in the maze, so the duel goes to your rival')
    : R.daily
    ? (finished ? (won ? '📅 Daily cleared, and you beat the Ghost!' : '📅 Daily cleared') : '📅 Lost in today\'s maze')
    : (won ? '👻 You beat the Ghost!' : 'The Ghost takes it.');
  showModal(`
    <h2>${title}</h2>
    <div class="sub">${R.community
      ? 'A track someone else built. Your attempt is recorded on it: attempts, finishers and best time are what push a circuit up the community chart.'
      : R.pvp
      ? (won ? 'Head to head, your runner had the line. The stake and the bettors\' pool settle on-chain.'
             : 'Your rival took this one. Backers of the winning side split the pool.')
      : R.daily
      ? (finished ? 'Today\'s maze is generated on-chain and is the same for every player.'
                  : 'Today\'s maze got the better of your runner. It never touches your League progress. Come back tomorrow.')
      : (won ? 'It has trained on every practice run anyone has taken, and you still had the line.'
             : 'It learns from everyone. Train more and come back tomorrow.')}</div>
    <div style="margin-top:12px">
      <div class="rewardLine"><span>Result</span><b>${finished ? R.lr.steps[0] + ' steps' : 'DNF'}</b></div>
      <div class="rewardLine"><span>Balance</span><b>${PET.bytes} BYTES</b></div>
      ${GHOST ? `<div class="rewardLine"><span>Record vs Ghost</span><b>${GHOST.wins}W / ${GHOST.losses}L</b></div>` : ''}
    </div>
    <div class="modalBtns"><button class="btn mint" id="mOk">Done</button></div>`);
  $('mOk').onclick = () => { SND.click(); closeModal(); renderAll(); };
}

function showChampion() {
  SND.fanfare();
  showModal(`
    <h2 style="text-align:center">👑</h2>
    <h2 style="text-align:center">MAZE MASTER</h2>
    <div class="sub" style="text-align:center;margin-top:8px">${esc(PET.name)} out-thought The Minotaur itself.<br>
    Raised from a wall-bonking hatchling to a Labyrinth champion. That brain lives on-chain,
    and everything it knows, you taught it, one training run at a time.<br><br>
    The league stays open. Legends defend their crowns.</div>
    <div class="modalBtns"><button class="btn amber" id="mOk">Forever zoom 🏎</button></div>`);
  $('mOk').onclick = () => { SND.click(); closeModal(); };
}

// ------------------------------------------------------------ breeding parlor
// Pets are ERC-721 tokens (stage 4). The Parlor is the token-native corner of
// the UI: your stable, the stud market, and the retire-to-breed lineage. All
// reads are TOKEN-keyed — the rest of the game still drives your ACTIVE pet.
// StudListed(uint256 indexed tokenId, uint256 feeBytes) — topic0 for eth_getLogs.
const STUD_LISTED_TOPIC = '0x091a341c318fde8d329cc1912817f3011aed7b7395c6b3253514b322b822987c';
// Bred(uint256 indexed child, uint256 indexed stud, uint256 indexed dam, uint32 generation, uint256 studFeePaid)
//   topics[0]=sig  topics[1]=child  topics[2]=stud  topics[3]=dam
// The progeny surface (PFL-proven substitute value driver for a retired stud)
// is enumerated by scanning these — a pet's children are the logs whose stud OR
// dam topic equals the pet. No on-chain child list is stored; Breeding.childCount
// gives the cheap badge number, the event scan gives the actual foals.
const BRED_TOPIC = '0x1d39e96174146c9fdae7bf16d5f218ec28e21c96490b720d88d0a26252e34877';
const genLabel = (g) => g > 0 ? `Gen ${g}` : 'Founder';

/// Cheap progeny-count badge (Breeding.childCount). 0 on any deployment/backend
/// without it, so the UI never breaks.
async function chChildCount(id) {
  try { return Number((await RPC.call(BREEDING(), SEL.childCount, ['uint256'], [id], ['uint']))[0]); }
  catch (e) { return 0; }
}
/// A pet's children (name, generation, record, health) via the Bred event scan.
/// `winning` counts foals with at least one win — the signal that justifies a
/// rising stud fee. Kept lazy (only called from the pedigree drawer / stud
/// cards) so the parlor list stays snappy.
async function chProgeny(id) {
  const want = BigInt(id);
  let logs = [];
  try {
    logs = await RPC.rpc('eth_getLogs',
      [{ address: BREEDING(), fromBlock: '0x0', toBlock: 'latest', topics: [BRED_TOPIC] }]);
  } catch (e) { return { children: [], count: 0, winning: 0 }; }
  const kids = [];
  for (const lg of (logs || [])) {
    const t = lg.topics || [];
    const stud = t[2] != null ? BigInt(t[2]) : -1n;
    const dam = t[3] != null ? BigInt(t[3]) : -1n;
    if (stud === want || dam === want) kids.push(Number(BigInt(t[1])));
  }
  const seen = new Set(); const uniq = kids.filter(k => (seen.has(k) ? false : seen.add(k)));
  const children = [];
  for (const kid of uniq) {
    const [pet, health, lin] = await Promise.all([
      chPetByToken(kid).catch(() => ({ name: '', wins: 0, races: 0 })),
      chTokenHealth(kid), chTokenLineage(kid),
    ]);
    children.push({ id: kid, name: pet.name, wins: pet.wins, races: pet.races, gen: lin.generation, health });
  }
  const winning = children.filter(c => Number(c.wins) > 0).length;
  return { children, count: children.length, winning };
}

/// Raw Pet struct for one token. getPetByToken returns (Pet memory), whose ABI
/// wraps the tuple behind a leading offset word — on chain we strip it and hand
/// the inner data to RPC.decode; the demo backend returns the object directly.
async function chPetByToken(id) {
  const raw = await RPC.call(GAME(), SEL.getPetByToken, ['uint256'], [id]);
  if (!RPC.decode) return raw;   // demo backend already returns a decoded object
  const hex = raw.startsWith('0x') ? raw.slice(2) : raw;
  const inner = '0x' + hex.slice(64);   // drop the tuple-offset word
  const d = RPC.decode(
    ['bool', 'string', 'uint8', 'uint16', 'uint', 'uint', 'uint8[3]', 'uint', 'uint', 'uint', 'uint', 'bool'],
    inner);
  return { exists: d[0], name: d[1], paint: d[2], trainRaces: d[7], races: d[8], wins: d[9], bred: d[11] };
}
async function chTokenHealth(id) {
  try { return (await RPC.call(GAME(), SEL.healthOfToken, ['uint256'], [id], ['uint8']))[0]; } catch (e) { return 0; }
}
async function chTokenScoutable(id) {
  try { return (await RPC.call(PETLENS(), SEL.scoutableToken, ['uint256'], [id], ['bool']))[0]; } catch (e) { return false; }
}
async function chTokenLineage(id) {
  try {
    const [stud, dam, gen] = await RPC.call(BREEDING(), SEL.lineage, ['uint256'], [id],
      ['uint256big', 'uint256big', 'uint']);
    return { stud, dam, generation: gen };
  } catch (e) { return { stud: 0n, dam: 0n, generation: 0 }; }
}
async function chStudInfo(id) {
  let listed = false, fee = 0n, retired = false;
  try { listed = (await RPC.call(BREEDING(), SEL.studListed, ['uint256'], [id], ['bool']))[0]; } catch (e) {}
  try { [fee] = await RPC.call(BREEDING(), SEL.studFee, ['uint256'], [id], ['uint256big']); } catch (e) {}
  try { retired = (await RPC.call(BREEDING(), SEL.retired, ['uint256'], [id], ['bool']))[0]; } catch (e) {}
  return { listed, fee, retired };
}
async function chTokenOwner(id) {
  try { return (await RPC.call(PETLENS(), SEL.ownerOfToken, ['uint256'], [id], ['address']))[0]; } catch (e) { return ZERO_ADDR; }
}
/// The client-side selection IS the active pet now (no on-chain register).
async function chActiveToken() { return BigInt(SELECTED || 0); }
/// Enumerate a wallet's whole stable. No on-chain enumeration exists by
/// design; a token-count scan is fine at this scale (testnet / small game).
async function chTokensOwnedBy(who) {
  let total = 0;
  try { [total] = await RPC.call(NFT(), SEL.totalMinted, [], [], ['uint']); } catch (e) { return []; }
  const theirs = [];
  for (let id = 1; id <= total; id++) {
    const owner = await chTokenOwner(id);
    if (owner && owner.toLowerCase() === String(who).toLowerCase()) theirs.push(id);
  }
  return theirs;
}
async function chOwnedTokens() { return chTokensOwnedBy(RPC.from); }
/// The live stud list: every token ever listed (StudListed logs from block 0),
/// re-checked against the current studListed() flag so delistings drop out.
async function chStudTokens() {
  let logs = [];
  try {
    logs = await RPC.rpc('eth_getLogs',
      [{ address: BREEDING(), fromBlock: '0x0', toBlock: 'latest', topics: [STUD_LISTED_TOPIC] }]);
  } catch (e) { return []; }
  const seen = new Set(), ids = [];
  for (const lg of (logs || [])) {
    const id = BigInt(lg.topics[1]);
    if (!seen.has(id)) { seen.add(id); ids.push(Number(id)); }
  }
  const live = [];
  for (const id of ids) { const s = await chStudInfo(id); if (s.listed) live.push({ id, fee: s.fee }); }
  return live;
}

// -- bundled per-token card data (name, record, badges, lineage, stud state) --
async function tokenCard(id) {
  const [pet, health, lin, stud, owner, kids] = await Promise.all([
    chPetByToken(id).catch(() => ({ name: '', races: 0, wins: 0, bred: false })),
    chTokenHealth(id), chTokenLineage(id), chStudInfo(id), chTokenOwner(id), chChildCount(id),
  ]);
  return { id, pet, health, gen: lin.generation, lineage: lin, stud, owner, kids };
}

let PARLOR = { studs: [], active: 0n, cards: [] };
async function renderParlor() {
  const wrap = $('parlorPanel'); if (!wrap) return;
  if (!BREEDING()) { wrap.innerHTML = `<div class="card"><div class="rec">Breeding isn't wired on this deployment.</div></div>`; return; }
  wrap.innerHTML = `<div class="card"><div class="rec" style="color:var(--ink-dim)">📖 Reading the stud book on-chain…</div></div>`;
  let mine = [], active = 0n, studLive = [];
  try { mine = await chOwnedTokens(); } catch (e) {}
  try { active = await chActiveToken(); } catch (e) {}
  try { studLive = await chStudTokens(); } catch (e) {}
  const cards = [];
  for (const id of mine) cards.push(await tokenCard(id));
  // studs owned by others: fetch their card too (name/record/health/owner)
  const studCards = [];
  for (const s of studLive) {
    const c = await tokenCard(s.id); c.fee = s.fee;
    c.prog = await chProgeny(s.id);   // count + winning-progeny drive the stud fee
    studCards.push(c);
  }
  PARLOR = { studs: studLive, active, cards };

  const activeId = active ? BigInt(active) : 0n;
  const stableHtml = cards.length ? cards.map(c => {
    const isActive = activeId !== 0n && BigInt(c.id) === activeId;
    const badge = BADGES[c.health] || BADGES[0];
    const newborn = c.pet.bred && (!c.pet.name || c.pet.name === '');
    const listed = c.stud.listed;
    const nm = c.pet.name || (newborn ? 'Unnamed foal' : `Pet #${c.id}`);
    return `<div class="card" style="padding:14px;margin-bottom:10px;${newborn ? 'border:1px solid var(--amber)' : ''}">
      <div style="display:flex;justify-content:space-between;align-items:baseline;gap:8px">
        <b style="font-size:15px">${esc(nm)}</b>
        <span class="rec" style="color:var(--ink-dim)">#${c.id} · ${genLabel(c.gen)}${isActive ? ' · <b style="color:var(--mint)">selected</b>' : ''}</span>
      </div>
      <div class="rewardLine"><span>Finish rating</span><b title="${esc(badge.tip)}">${badge.icon} ${badge.label}</b></div>
      <div class="rewardLine"><span>Record</span><b>${c.pet.wins}W · ${c.pet.races} raced</b></div>
      ${c.gen > 0 ? `<div class="rewardLine"><span title="How many generations of breeding stand behind this pet.">Lineage</span><b>${genLabel(c.gen)}</b></div>` : ''}
      ${c.kids > 0 ? `<div class="rewardLine"><span title="Foals sired or borne. A retired stud's bloodline is its value. Open the pedigree to meet them.">Progeny</span><b>🐎 ${c.kids} ${c.kids === 1 ? 'foal' : 'foals'}</b></div>` : ''}
      ${c.health === 4 ? `<div class="sub" style="margin-top:8px;border-left:3px solid var(--amber);padding-left:10px"><b>🐎 Retired to stud.</b> Racing days are behind it, but venues stay open as <b>exhibitions</b> (no earnings, brain frozen). Its bloodline races on.</div>` : ''}
      ${newborn ? `<div class="sub" style="margin-top:8px;border-left:3px solid var(--amber);padding-left:10px">
        <b>Newborn.</b> Born unnamed and on the <b title="Inherited instincts: a bred foal trains gently, guessing on only 20% of its moves, since a full reset would erase what it was born knowing.">cooled schedule (guesses on only 20% of moves)</b>. Give it a name and start its ~80-race arc.</div>` : ''}
      <div class="modalBtns" style="margin-top:10px;justify-content:flex-start;flex-wrap:wrap;gap:6px">
        ${!isActive ? `<button class="btn ghost small" data-act="active" data-id="${c.id}">Select</button>` : ''}
        ${newborn ? `<button class="btn mint small" data-act="name" data-id="${c.id}">✏️ Name it</button>` : ''}
        ${listed
          ? `<button class="btn amber small" data-act="delist" data-id="${c.id}">Delist from stud</button>
             <span class="rec" style="align-self:center;color:var(--ink-dim)">listed · ${fmtBytes(c.stud.fee)} 🪙</span>`
          : `<button class="btn ghost small" data-act="list" data-id="${c.id}">List at stud</button>`}
        <button class="btn cyan small" data-act="breed" data-id="${c.id}">🧬 Breed…</button>
        <button class="btn ghost small" data-act="scout" data-id="${c.id}">🔭 Pedigree</button>
      </div>
    </div>`;
  }).join('') : `<div class="card" style="padding:16px"><div class="rec">You don't own a pet yet. Hatch one from the header to start your stable.</div></div>`;

  const studHtml = studCards.length ? studCards.map(c => {
    const mineOwned = c.owner && c.owner.toLowerCase() === RPC.from.toLowerCase();
    const badge = BADGES[c.health] || BADGES[0];
    const nm = c.pet.name || `Pet #${c.id}`;
    return `<div class="card" style="padding:14px;margin-bottom:10px">
      <div style="display:flex;justify-content:space-between;align-items:baseline;gap:8px">
        <b style="font-size:15px">${esc(nm)}</b>
        <span class="rec" style="color:var(--ink-dim)">#${c.id} · ${genLabel(c.gen)}</span>
      </div>
      <div class="rewardLine"><span title="Paid in BYTES to the stud's owner. Strong bloodlines earn passively.">Stud fee</span><b>${fmtBytes(c.fee)} 🪙${mineOwned ? ' · <span style="color:var(--ink-dim)">yours (free)</span>' : ''}</b></div>
      <div class="rewardLine"><span>Owner</span><b style="font-family:monospace;font-size:11px">${mineOwned ? 'you' : c.owner.slice(0, 6) + '…' + c.owner.slice(-4)}</b></div>
      <div class="rewardLine"><span>Finish rating</span><b>${badge.icon} ${badge.label}</b></div>
      <div class="rewardLine"><span>Record</span><b>${c.pet.wins}W · ${c.pet.races} raced</b></div>
      <div class="rewardLine"><span title="Foals sired, and how many have won a race. A proven bloodline is what justifies the stud fee.">Progeny</span><b>🐎 ${c.prog ? c.prog.count : 0}${c.prog && c.prog.winning > 0 ? ` · <span style="color:var(--mint)">${c.prog.winning} winning</span>` : ''}</b></div>
      <div class="modalBtns" style="margin-top:10px;justify-content:flex-start;gap:6px">
        <button class="btn mint small" data-act="breedwith" data-id="${c.id}">🧬 Breed with this stud</button>
        <button class="btn ghost small" data-act="scout" data-id="${c.id}">🔭 Pedigree</button>
      </div>
    </div>`;
  }).join('') : `<div class="card" style="padding:16px"><div class="rec" style="color:var(--ink-dim)">No pets are standing at stud right now. List one of yours above, or breed two of your own for free.</div></div>`;

  wrap.innerHTML = `
    <div class="sub" style="border-left:3px solid var(--amber);padding-left:10px;margin-bottom:12px">
      🐎 <b>Breeding Parlor.</b> Every pet is an NFT you own. Stand a strong runner at stud to earn BYTES,
      or breed a foal that inherits its parents' instincts. <b>The first breeding permanently retires
      both parents from racing</b>. Their bloodline races on instead.</div>
    <div class="card" style="padding:12px 14px;margin-bottom:12px;display:flex;gap:8px;flex-wrap:wrap;align-items:center">
      <b style="font-size:13.5px;margin-right:auto">New pet</b>
      <button class="btn ghost small" data-act="hatch">🥚 Hatch a wild egg · 3 USDC</button>
      ${GENESIS() ? `<button class="btn mint small" data-act="starter">⭐ Adopt a Genesis starter · 3 USDC</button>` : ''}
    </div>
    <div class="sectionTitle">Your stable</div>
    ${stableHtml}
    <div class="sectionTitle" style="margin-top:16px">Standing at stud</div>
    ${studHtml}`;

  wrap.querySelectorAll('button[data-act]').forEach(btn => {
    const id = Number(btn.dataset.id), act = btn.dataset.act;
    btn.onclick = () => {
      SND.click();
      if (act === 'active') doSetActive(id);
      else if (act === 'name') { chActiveToken().then(t => { if (t && BigInt(t) === BigInt(id)) showRename(); else doSetActive(id, true); }); }
      else if (act === 'list') openListStud(id);
      else if (act === 'delist') doDelist(id);
      else if (act === 'breed') openBreedModal({ dam: id });
      else if (act === 'breedwith') openBreedModal({ stud: id });
      else if (act === 'scout') openTokenScout(id);
      else if (act === 'hatch') showOnboarding();
      else if (act === 'starter') openStarterPicker();
    };
  });
}
const fmtBytes = (v) => { const n = typeof v === 'bigint' ? v : BigInt(v || 0); return n === 0n ? '0' : n.toString(); };

/// Pure CLIENT selection — no transaction. The chain has no active-pet
/// register anymore; every gameplay tx carries the tokenId explicitly.
async function doSetActive(id, thenName) {
  setSelectedId(id);
  await refreshPet(); await refreshBrain(); renderAll();
  try { renderParlor(); } catch (e) {}
  if (thenName) showRename(); else toast(`Now playing pet #${id}. No transaction needed to switch.`);
}
function openListStud(id) {
  showModal(`
    <h2>📢 List pet #${id} at stud</h2>
    <div class="sub">Set your asking fee in <b>BYTES</b> (0 is allowed). Requesters pay it straight to you.
    A strong bloodline earns while you sleep. Listing does <b>not</b> retire the pet; only an actual breeding does.</div>
    <div style="margin-top:12px"><input type="number" id="feeInput" min="0" value="10" style="width:100%"></div>
    <div class="modalBtns">
      <button class="btn ghost" id="mCancel">Cancel</button>
      <button class="btn mint" id="mOk">Stand at stud</button>
    </div>`);
  $('mCancel').onclick = closeModal;
  $('mOk').onclick = async () => {
    const fee = Math.max(0, Math.floor(Number($('feeInput').value) || 0));
    try {
      await sendTx('listStud', SEL.listStud, ['uint256', 'uint256'], [id, fee], BREEDING());
      SND.chime(); closeModal(); toast(`Pet #${id} is standing at stud for ${fee} 🪙.`);
      renderParlor();
    } catch (e) {}
  };
}
async function doDelist(id) {
  try {
    await sendTx('delistStud', SEL.delistStud, ['uint256'], [id], BREEDING());
    toast(`Pet #${id} pulled from stud.`); renderParlor();
  } catch (e) {}
}

/// Breed flow. preset = { dam } (breed FROM one of yours) or { stud } (breed
/// WITH a listed stud). Both parents are chosen in the modal so self-stud (two
/// of your own, free) and external studs share one path.
async function openBreedModal(preset) {
  showModal(`<h2>🧬 Breeding…</h2><div class="sub">Reading the stud book…</div>`);
  let mine = [], studLive = [];
  try { mine = await chOwnedTokens(); } catch (e) {}
  try { studLive = await chStudTokens(); } catch (e) {}
  if (mine.length === 0) { showModal(`<h2>🧬 Breeding</h2><div class="sub">You need a pet of your own to breed. Hatch one first.</div><div class="modalBtns"><button class="btn ghost" id="mCancel">Close</button></div>`); $('mCancel').onclick = closeModal; return; }
  const names = {};
  for (const id of mine) { try { names[id] = (await chPetByToken(id)).name; } catch (e) { names[id] = ''; } }
  const studFees = {}; for (const s of studLive) studFees[s.id] = s.fee;
  // stud choices = your own tokens (free) + listed studs (fee). Dedup by id.
  const studIds = [...new Set([...mine, ...studLive.map(s => s.id)])];
  for (const sid of studLive.map(s => s.id)) if (!names[sid]) { try { names[sid] = (await chPetByToken(sid)).name; } catch (e) { names[sid] = ''; } }
  const damDefault = preset.dam || mine.find(id => id !== preset.stud) || mine[0];
  const studDefault = preset.stud || mine.find(id => id !== damDefault) || studIds.find(id => id !== damDefault) || studIds[0];
  const breedUsdc = await chFee(BREEDING(), SEL.breedFee, 2_000_000n);   // Breeding.BREED_FEE (USDC)
  const damOpts = mine.map(id => `<option value="${id}" ${id === damDefault ? 'selected' : ''}>${esc(names[id] || 'Pet #' + id)} (#${id})</option>`).join('');
  const studOpts = studIds.map(id => {
    const isMine = mine.includes(id);
    const feeTxt = isMine ? 'yours · free' : `${fmtBytes(studFees[id] || 0n)} 🪙`;
    return `<option value="${id}" ${id === studDefault ? 'selected' : ''}>${esc(names[id] || 'Pet #' + id)} (#${id}) · ${feeTxt}</option>`;
  }).join('');
  showModal(`
    <h2>🧬 Breed a foal</h2>
    <div class="sub" style="border-left:3px solid var(--coral);padding-left:10px">
      <b style="color:var(--coral)">First breeding permanently retires BOTH parents from racing.</b>
      They keep breeding forever, but their league/wager/tournament days end here.</div>
    <div style="margin-top:12px">
      <label class="rec">Dam (yours)</label>
      <select id="damSel" style="width:100%;margin:4px 0 10px">${damOpts}</select>
      <label class="rec">Stud (yours = free · listed = pays the owner)</label>
      <select id="studSel" style="width:100%;margin:4px 0 6px">${studOpts}</select>
    </div>
    <div class="rewardLine"><span>Stud fee</span><b id="feeLine">—</b></div>
    <div id="breedCost" title="Flat anti-spam charge, paid in USDC to the q-racing Treasury exactly like the hatch fee."></div>
    <div id="kindWarn"></div>
    <div class="sub" id="foalNote" style="margin-top:6px">The foal inherits its parents' instincts at 40% and is born <b>unnamed</b> on the cooled training schedule: 0% race-ready at birth, by design.</div>
    <div class="modalBtns">
      <button class="btn ghost" id="mCancel">Cancel</button>
      <button class="btn mint" id="mBreed">Breed</button>
    </div>`);
  // Breeding.breed crosses brains with engine.breedBrains: the foal takes the
  // parents' brain KIND, so two parents of one kind breed (two tabular pets, or
  // two neural Genesis-line pets); mixed kinds revert KindMismatch before any
  // fee (audit fix 2026-10-03, research/nn-breeding.md). Pre-flight it.
  const kinds = {};
  const kindOf = async (id) => {
    if (kinds[id] === undefined) { try { kinds[id] = (await RPC.call(ENGINE_A(), SEL.brainKind, ['uint256'], [id], ['uint8']))[0]; } catch (e) { kinds[id] = 0; } }
    return kinds[id];
  };
  const updateFee = async () => {
    const stud = Number($('studSel').value), dam = Number($('damSel').value);
    const isMine = mine.includes(stud);
    $('feeLine').textContent = stud === dam ? 'pick two different pets' : (isMine ? '0 (your own stud)' : `${fmtBytes(studFees[stud] || 0n)} 🪙`);
    const [ks, kd] = [await kindOf(stud), await kindOf(dam)];
    const mixed = ks !== kd, nn = !mixed && ks !== 0;
    $('kindWarn').innerHTML = mixed ? `<div class="sub" style="border-left:3px solid var(--coral);padding-left:10px;margin-top:8px"><b style="color:var(--coral)">Can't cross these brains.</b> ${ks !== 0 ? 'The stud' : 'The dam'} has a neural brain (a Genesis line) and the other a tabular one. Pick two neural parents or two tabular parents.</div>` : '';
    $('foalNote').innerHTML = nn
      ? 'A <b>neural foal</b>: it takes whole neurons from either parent (15% mutation) and its duel instincts at 40%. Born <b>unnamed</b>. Raise it by <b>budding it into World 1</b>, like a starter.'
      : "The foal inherits its parents' instincts at 40% and is born <b>unnamed</b> on the cooled training schedule: 0% race-ready at birth, by design.";
    $('mBreed').disabled = stud === dam || mixed;
  };
  $('damSel').onchange = updateFee; $('studSel').onchange = updateFee; updateFee();
  fillUsdcCost('breedCost', BREEDING(), breedUsdc, 'Breeding fee');
  $('mCancel').onclick = closeModal;
  $('mBreed').onclick = async () => {
    const stud = Number($('studSel').value), dam = Number($('damSel').value);
    if (stud === dam) return;
    $('mBreed').disabled = true;
    try {
      // USDC breed fee: approve-then-call (the BYTES stud fee needs no approval: burn+mint)
      await payUsdc(BREEDING(), breedUsdc, 'breeding', () => sendTx('breed', SEL.breed, ['uint256', 'uint256'], [stud, dam], BREEDING()));
      SND.chime();
      questEvent('bred');
      // the foal is simply the newest token you own — select it client-side
      const child = await selectNewestOwned();
      await refreshPet(); await refreshBrain(); renderAll();
      closeModal();
      promptNameNewborn(Number(child || 0));
    } catch (e) { $('mBreed').disabled = false; }
  };
}
function promptNameNewborn(childId, opts = {}) {
  const suggested = NAME_IDEAS[Math.floor(Math.random() * NAME_IDEAS.length)];
  const st = opts.starter;
  showModal((st ? `
    <h2>${st.icon} Your ${esc(st.name)} starter is here!</h2>
    <div class="sub">Pet <b>#${childId}</b> is a fresh bud of the <b>${esc(st.name)}</b> line (${esc(st.tag)}) and is now selected in your stable.
    It's born <b>unnamed</b> and <b title="A bud of CERTIFIED stock: every post-certification training regime measured destroys the certified transfer, so it is born frozen. Raise its line by budding it into worlds (Worlds tab).">frozen (certified stock)</b>.
    Name it, then bud it into <b>World 1</b> from the Worlds tab.</div>` : `
    <h2>🍼 Your foal is born!</h2>
    <div class="sub">Pet <b>#${childId}</b> inherited its parents' instincts and is now selected in your stable.
    It's born <b>unnamed</b> and trains on the
    <b title="Inherited instincts: a bred foal trains gently, guessing on only 20% of its moves, since a full reset would corrupt what it was born knowing.">cooled schedule (guesses on only 20% of moves)</b>.
    Name it, then start its training arc.</div>`) + `
    <div style="margin-top:14px"><input type="text" id="nameInput" maxlength="14" placeholder="${st ? 'Name your starter…' : 'Name your foal…'}" value="${suggested}"></div>
    <div class="modalBtns">
      <button class="btn ghost" id="mDice">🎲</button>
      <button class="btn mint" id="mOk" style="flex:3">Name &amp; raise it</button>
    </div>`, false);
  $('mDice').onclick = () => { $('nameInput').value = NAME_IDEAS[Math.floor(Math.random() * NAME_IDEAS.length)]; SND.click(); };
  $('mOk').onclick = async () => {
    const n = ($('nameInput').value.trim() || suggested).slice(0, 14);
    try { await sendTx('rename', SEL.rename, ['uint256', 'string'], [childId, n]); await refreshPet(); } catch (e) {}
    SND.chime(); closeModal(); renderAll();
    playBirthAnim();   // no-op when the pet canvas isn't on screen (e.g. still in the parlor)
    toast(st ? `${esc(n)} joins your stable: ${esc(st.name)} bloodline, certified stock. ⭐` : `${esc(n)} joins your stable: trained gently, born knowing. 🧬`);
    if (st && opts.fromOnboarding) tutEvent('hatched');
  };
}

/// Token-native scout with a pedigree view — the parlor's "pet detail".
async function openTokenScout(id) {
  showModal(`<h2>🔭 Reading pedigree…</h2><div class="sub">#${id}</div>`);
  const c = await tokenCard(id);
  const badge = BADGES[c.health] || BADGES[0];
  const nm = c.pet.name || `Pet #${id}`;
  // one generation of pedigree — parents (and their generation if bred)
  let pedigree = `<div class="rec" style="color:var(--ink-dim)">Founder. No recorded parents.</div>`;
  if (c.gen > 0 && (c.lineage.stud || c.lineage.dam)) {
    const sName = await parentLabel(c.lineage.stud);
    const dName = await parentLabel(c.lineage.dam);
    pedigree = `<div class="rewardLine"><span>Sire (stud)</span><b>${sName}</b></div>
                <div class="rewardLine"><span>Dam</span><b>${dName}</b></div>`;
  }
  const prog = await chProgeny(id);
  let progHtml;
  if (!prog.count) {
    progHtml = `<div class="rec" style="color:var(--ink-dim)">No foals yet. Stand it at stud, or breed it with one of your own.</div>`;
  } else {
    const rows = prog.children.map(k => {
      const kb = BADGES[k.health] || BADGES[0];
      const knm = k.name || `Pet #${k.id}`;
      return `<div class="rewardLine"><span>${esc(knm)} <span class="rec" style="color:var(--ink-dim)">#${k.id} · ${genLabel(k.gen)}</span></span>
        <b>${k.wins}W · ${k.races} raced <span title="${esc(kb.tip)}">${kb.icon}</span></b></div>`;
    }).join('');
    progHtml = `<div class="rec" style="color:var(--ink-dim);margin-bottom:4px">🐎 <b>${prog.count}</b> ${prog.count === 1 ? 'foal' : 'foals'}${prog.winning > 0 ? ` · <b style="color:var(--mint)">${prog.winning} winning</b>` : ''}. A proven bloodline is what lifts the stud fee.</div>${rows}`;
  }
  showModal(`
    <h2>🔭 ${esc(nm)}</h2>
    <div class="sub">#${id} · ${genLabel(c.gen)}${c.stud.retired ? ' · <b style="color:var(--amber)">🐎 retired to stud</b>' : ''}</div>
    <div style="margin-top:12px">
      <div class="rewardLine"><span>Finish rating</span><b title="${esc(badge.tip)}">${badge.icon} ${badge.label}</b></div>
      <div class="rewardLine"><span>Record</span><b>${c.pet.wins}W · ${c.pet.races} raced</b></div>
      <div class="rewardLine"><span>Standing at stud</span><b>${c.stud.listed ? `yes · ${fmtBytes(c.stud.fee)} 🪙` : 'no'}</b></div>
    </div>
    <div class="sectionTitle" style="margin:14px 0 6px">Pedigree</div>
    ${pedigree}
    <div class="sectionTitle" style="margin:14px 0 6px">Progeny</div>
    ${progHtml}
    <div class="modalBtns"><button class="btn ghost" id="mCancel">Close</button></div>`);
  $('mCancel').onclick = closeModal;
}
async function parentLabel(tokenBig) {
  const id = Number(tokenBig || 0); if (!id) return '—';
  try {
    const [pet, lin] = await Promise.all([chPetByToken(id).catch(() => ({ name: '' })), chTokenLineage(id)]);
    return `${esc(pet.name || 'Pet #' + id)} <span class="rec" style="color:var(--ink-dim)">(#${id} · ${genLabel(lin.generation)})</span>`;
  } catch (e) { return `Pet #${id}`; }
}

// ------------------------------------------------------------ tabs & actions
function switchTab(name) {
  for (const t of ['league', 'garage', 'race', 'boards', 'build', 'arena', 'parlor', 'worlds']) {
    if (!$('tab-' + t)) continue;
    $('tab-' + t).style.display = t === name ? '' : 'none';
    $('tabBtn-' + t).classList.toggle('active', t === name);
  }
  // Worlds (campaign / community / Inverted Ghost / lineage / Monday pot) live
  // in ui/campaign.js; brackets render inside the Arena from the same file.
  if (name === 'worlds' && window.CAMPAIGN) CAMPAIGN.render().catch(e => console.warn('worlds', e));
  if (name === 'arena' && window.CAMPAIGN) CAMPAIGN.renderBrackets().catch(e => console.warn('brackets', e));
  // pull fresh arena state whenever the tab is opened; never let it throw
  if (name === 'arena') { refreshArena().then(renderArena).catch(() => {}); questEvent('arenaPeek'); }
  if (name === 'parlor') renderParlor().catch(() => {});
  renderIqVisuals();        // gauge/chart lens depends on which tab is active
  tutOneLiner(name);        // first-visit diegetic one-liner (once per tab)
  tutRefreshSoon();         // reposition/repaint any active coach mark for the new tab
}
function renderRaceTabPlaceholder() {
  if (R) return;
  $('racePanel').innerHTML = `<div class="card racePlaceholder">
    <div class="big">🏟</div>
    <b>No race running.</b><br>Enter a League event or watch a training replay.<br>The grandstand view lives here.</div>`;
}
async function feedPet() {
  if (PET.bytes < SNACK_PRICE[PET.upgrades[0]]) return;
  try {
    await sendTx('feed', SEL.feed, ['uint256'], [SELECTED]);
    await refreshPet();
    feedBurst = 1;
    SND.feed();
    toast(pick([`${esc(PET.name)} munches happily! 🍩`, 'Nom nom nom.', 'Premium fuel!']));
    renderAll();
    tutEvent('feed');
  } catch (e) {}
}
function showOnboarding() {
  const suggested = NAME_IDEAS[Math.floor(Math.random() * NAME_IDEAS.length)];
  const demo = !!window.NET_LABEL;                 // demo build: free hatch + "watch first"
  const canWatch = demo && RPC._demo && typeof RPC._demo.exhibition === 'function';
  // T0 intro — S1 + S2 as two short beats, then name-and-hatch.
  showModal(`
    <h2>🥚 A wild race-car hatches!</h2>
    <div class="sub">${STORY.s1}<br><br>${STORY.s2}</div>
    <div class="sub" style="margin-top:10px;border-left:3px solid var(--amber);padding-left:10px">
    ${demo ? STORY.feeDemo : STORY.feeOnChain}</div>
    <div style="margin-top:16px">
      <input type="text" id="nameInput" maxlength="14" placeholder="Name your runner…" value="${suggested}">
    </div>
    <div id="hatchCost" style="margin-top:10px"></div>
    <div class="modalBtns">
      <button class="btn ghost" id="mDice">🎲</button>
      <button class="btn mint" id="mStart" style="flex:3">Hatch &amp; start engines</button>
    </div>
    ${GENESIS() ? `<div class="modalBtns" style="margin-top:10px"><button class="btn ghost" id="mStarter" style="flex:1" title="Skip the wild egg: adopt a bud of one of the three certified founder lines.">⭐ Or adopt a Genesis starter…</button></div>` : ''}
    ${canWatch ? `<div class="modalBtns" style="margin-top:10px"><button class="btn ghost" id="mWatchFirst" style="flex:1">${STORY.demoWatch}</button></div>` : ''}
    ${PET && PET.exists ? `<div class="modalBtns" style="margin-top:10px"><button class="btn ghost" id="mCancelHatch" style="flex:1">Cancel</button></div>` : ''}`, !!(PET && PET.exists));
  if ($('mCancelHatch')) $('mCancelHatch').onclick = closeModal;
  if (canWatch) $('mWatchFirst').onclick = () => { SND.click(); tutWatchRace(); };
  $('mDice').onclick = () => { $('nameInput').value = NAME_IDEAS[Math.floor(Math.random() * NAME_IDEAS.length)]; SND.click(); };
  if ($('mStarter')) $('mStarter').onclick = () => { SND.click(); openStarterPicker({ fromOnboarding: true }); };
  chFee(GAME(), SEL.petPrice, 3_000_000n).then(p => fillUsdcCost('hatchCost', GAME(), p, 'Hatch fee')).catch(() => {});
  $('mStart').onclick = async () => {
    const n = ($('nameInput').value.trim() || suggested).slice(0, 14);
    $('mStart').disabled = true;
    try {
      // Hatch charges petPrice in USDC (transferFrom -> Treasury): approve, then hatch.
      const price = await chFee(GAME(), SEL.petPrice, 3_000_000n);
      await payUsdc(GAME(), price, 'hatching', () => sendTx('createPet', SEL.createPet, ['string'], [n]));
      await selectNewestOwned();   // play the fresh hatchling immediately
      await refreshPet(); await refreshBrain();
      SND.chime(); closeModal(); renderAll();
      playBirthAnim();                              // droplet -> puddle -> pet (skippable)
      toast(`${esc(n)} is on-chain. Try a training session! 🧠`);
      tutEvent('hatched');                          // start the on-rails tour (T0 → T1)
    } catch (e) { $('mStart').disabled = false; }
  };
}
// ---- Genesis starter picker (owner ruling 2026-09-05: three starter lines,
// Pokemon-style — three MEASURED playstyles, each a certified star). A starter
// is a mutated self-cross BUD of its line, hatched through PocketGP as a
// first-class pet: born unnamed, bred (cooled schedule) and, for NN lines,
// born GRADUATED (frozen: every post-certification TD regime measured destroys
// certified transfer, so a starter is raised by BUDDING into worlds).
const STARTER_LINES = [
  { icon: '🪜', name: 'Ladder sprinter', tag: 'junction sprinter',
    blurb: 'Fastest through ladder junctions. The measured ladder-major: sharp at every fork, 336–427 on unseen ladders.' },
  { icon: '💫', name: 'Ring ace', tag: 'flow racer',
    blurb: 'A true specialist: rides venturi rings like rails (205), but ladders are not its game (976+).' },
  { icon: '⚖️', name: 'Balanced', tag: 'versatile line',
    blurb: 'Moderate everywhere (813–896): versatility over mastery. The honest all-rounder.' },
];
async function openStarterPicker(opts = {}) {
  if (!GENESIS()) { toast('Genesis is not wired on this deployment.'); return; }
  showModal(`<h2>⭐ Genesis starters</h2><div class="sub">Reading the starter lines…</div>`);
  let lines = [0, 0, 0], set = 0;
  try { [lines] = await RPC.call(GENESIS(), SEL.genStarterLines, [], [], ['uint256[3]']); } catch (e) {}
  try { [set] = await RPC.call(GENESIS(), SEL.genLinesSet, [], [], ['uint']); } catch (e) {}
  const fee = await chFee(GENESIS(), SEL.genMintFee, 3_000_000n);
  // a slot is live iff its registered carId is nonzero (linesSet is only the count)
  const live = (i) => lines && lines[i] !== undefined && BigInt(lines[i]) !== 0n;
  let pickIdx = [0, 1, 2].find(live);
  showModal(`
    <h2>⭐ Adopt a Genesis starter</h2>
    <div class="sub">Three founder lines, each a <b>certified star</b> with a measurably different racing style.
      Your starter is a fresh <b>bud of its line</b>: same bloodline, its own small mutation. It is born
      <b>certified stock and frozen</b> (training = selection): raise its lineage by <b>budding into worlds</b>.
      Lines configured: <b>${set}/3</b>.</div>
    <div class="starterGrid" style="display:grid;gap:10px;margin-top:12px">
      ${STARTER_LINES.map((l, i) => `<button class="starterCard ${live(i) ? '' : 'off'}" data-line="${i}" ${live(i) ? '' : 'disabled'}
        style="text-align:left;display:grid;grid-template-columns:44px 1fr;gap:10px;align-items:center;padding:12px;border-radius:12px;
        background:var(--card2);border:1px solid var(--line);color:var(--ink);cursor:${live(i) ? 'pointer' : 'not-allowed'};font-family:inherit;opacity:${live(i) ? 1 : .5}">
        <span style="font-size:28px;text-align:center">${l.icon}</span>
        <span><b style="font-size:14.5px">${l.name}</b> <span class="rec" style="color:var(--ink-dim);font-size:11.5px">· ${l.tag}${live(i) ? '' : ' · not registered yet'}</span>
        <span style="display:block;font-size:12.5px;color:var(--ink-dim);line-height:1.45;margin-top:3px">${l.blurb}</span></span></button>`).join('')}
    </div>
    <div id="starterCost" style="margin-top:12px"></div>
    <div class="modalBtns">
      <button class="btn ghost" id="mCancel">${opts.fromOnboarding ? '← Back' : 'Cancel'}</button>
      <button class="btn mint" id="mAdopt" style="flex:2" ${pickIdx === undefined ? 'disabled' : ''}>Adopt</button>
    </div>`, !opts.fromOnboarding);
  const paint = () => document.querySelectorAll('.starterCard').forEach(b => {
    const on = Number(b.dataset.line) === pickIdx;
    b.style.borderColor = on ? 'var(--mint)' : 'var(--line)';
    b.style.boxShadow = on ? '0 0 0 1px var(--mint) inset' : 'none';
  });
  document.querySelectorAll('.starterCard').forEach(b => b.onclick = () => { if (b.disabled) return; SND.click(); pickIdx = Number(b.dataset.line); paint(); $('mAdopt').textContent = `Adopt the ${STARTER_LINES[pickIdx].name}`; });
  paint();
  if (pickIdx !== undefined) $('mAdopt').textContent = `Adopt the ${STARTER_LINES[pickIdx].name}`;
  fillUsdcCost('starterCost', GENESIS(), fee, 'Starter fee');
  $('mCancel').onclick = () => { if (opts.fromOnboarding) showOnboarding(); else closeModal(); };
  $('mAdopt').onclick = async () => {
    if (pickIdx === undefined) return;
    $('mAdopt').disabled = true;
    try {
      await payUsdc(GENESIS(), fee, 'the starter', () => sendTx('mintStarter', SEL.genMintStarter, ['uint8'], [pickIdx], GENESIS()));
      const child = await selectNewestOwned();
      await refreshPet(); await refreshBrain(); renderAll();
      SND.fanfare();
      closeModal();
      promptNameNewborn(Number(child || 0), { starter: STARTER_LINES[pickIdx], fromOnboarding: !!opts.fromOnboarding });
    } catch (e) { $('mAdopt').disabled = false; }
  };
}
// Demo-only "Watch a race first" (§3): an instant rival-vs-rival exhibition on
// ROOKIE, driven through the SAME replay path as league/training races. The demo
// backend (RPC._demo.exhibition) simulates two shipped rival brains and stores
// the play-by-play; we read it back and hand it to playReplay untouched.
async function tutWatchRace() {
  closeModal();
  try {
    RPC._demo.exhibition(0);
    const lr = await chGetLastRace();
    playReplay(lr, 0, { training: true, exhibition: true });
    toast('🎬 Two rookies, no stakes. Hatch your own when it ends.', 3200);
  } catch (e) { showOnboarding(); }                 // fast path unavailable → back to hatch
}
function showRename() {
  showModal(`
    <h2>✏️ Rename</h2>
    <div style="margin-top:12px"><input type="text" id="nameInput" maxlength="14" value="${esc(PET.name)}"></div>
    <div class="modalBtns">
      <button class="btn ghost" id="mCancel">Cancel</button>
      <button class="btn mint" id="mOk">Save</button>
    </div>`);
  $('mCancel').onclick = closeModal;
  $('mOk').onclick = async () => {
    const n = $('nameInput').value.trim();
    if (n) { try { await sendTx('rename', SEL.rename, ['uint256', 'string'], [SELECTED, n.slice(0, 14)]); await refreshPet(); } catch (e) {} }
    closeModal(); renderAll();
  };
}

// ============================================================================
//   STORY + TUTORIAL LAYER
//   One fiction (five beats) and one small event-driven coach-mark engine.
//   The whole layer lives in this file, so BOTH builds (ui/ on-chain and demo/
//   local) share it verbatim. When localStorage 'pgp-tut'.done is set it never
//   mounts: every entry point below early-returns, so behaviour is exactly the
//   pre-tutorial app. Governed by the veteran-UX rule — text decays on
//   competence: each beat shows once, advances on a REAL action, and never
//   returns after finish or skip.
// ============================================================================
const STORY = {
  // --- Five beats (S1–S5). Diegetic, never a lore wall. ---
  s1: `Feral little race-cars hatch from stray eggs of code, somewhere in the machine. They can't drive. At all. They'll bonk every wall in the county.`,
  s2: `<b>You never steer.</b> You feed, train and tune. A tiny on-chain brain does the driving, and every training run literally rewires it.`,
  s3: `Five circuits, <b>Rookie to Legend</b>, run by rival crews. Winners eat BYTES.`,
  s4: `An old pack of four brains that never stopped evolving. It learns from every practice run anyone takes. The end-game boss.`,
  s5: `Great runners retire to breed. Instinct passes down. Your story is a lineage, not one pet.`,

  // --- First-visit one-liners (fire once each, stored as flags) ---
  parlorLine: `🧬 The Bloodline: great runners retire to stud, and their instinct passes down. Your story is a lineage, not one pet.`,
  arenaLine: `👻 The Ghost is in here. It learns from every practice run anyone takes.`,
  buildLine: `🔧 The fairness gate stays red until the maze is provably fair. Fun levers are amber, and they never block.`,

  // --- Tutorial coach marks (T1–T6) ---
  t1mood: `Your runner's <b>mood</b>. Feed it and it purrs; starve it and the engine coughs and sulks.`,
  t1full: `<b>FULLNESS.</b> A hungry runner drives with shaky paws: more random wrong turns on race day.`,
  t1iq: `<b>MAZE IQ</b> is how much of the maze it recognises. <b>CONFID.</b> is how sure it is. Dips are learning, not damage.`,
  t2: `Hungry runners drive with shaky paws. <b>Feed it.</b>`,
  t2full: `A snack steadies a <b>hungry</b> runner's paws before a race. Yours is full and broke right now. Snacks cost BYTES, which you win racing, so you'll feed after your first purse.`,
  t3: `Training <b>rewires the brain</b>. Run one session on Rookie.`,
  t3overlay: `Tap <b>🧠 instincts</b>: the green arrows are what it just learned.`,
  t4: `<div style="text-align:center"><b>Enter your first race.</b></div>`,
  t4open: `Your BYTES are earned on the track. <b>Open LEAGUE</b> and enter a race.`,
  t4win: `🏁 <b>BYTES earned. Winners eat.</b> `,
  t4lose: `Rivals trained longer. Train more, or race again. <b>On Rookie, losing costs nothing but pride.</b> `,
  t5: `<b>Spend your BYTES</b> here: a snack tier or a paint job.`,

  // moodline reactions during T1 (the pet comments on its own progress)
  react1: `😺 <b>Look at me.</b> Can't drive yet, but the vibes are immaculate.`,
  react2: `🥺 <b>I bonked 14 walls.</b> I am proud of every one.`,
  react3: `😼 <b>Rewire me.</b> A confidence dip just means I met something new.`,

  // T6 signpost (goals board) — the goal lines themselves live in QUESTS now.
  t6title: `🏁 You're a handler now`,
  t6body: `That's the loop: feed, train, race, spend, repeat. The rest you learn by doing.`,

  // Demo-only bits
  demoWatch: `🎬 Watch a race first`,
  feeOnChain: `Hatching costs <b>3 USDC</b>, a small spam deterrent. Wallets are free to make, so free hatching would let bots farm BYTES with throwaway pets. The fee goes to the q-racing <b>Treasury</b>, whose yield funds the weekly Monday pot.`,
  feeDemo: `<b>Practice USDC here</b> (you start with 25; the 💵 pill mints more). On-chain it costs 3 USDC, a spam deterrent paid to the q-racing Treasury.`,
  exitCta: `🔗 <b>This is the sandbox.</b> The real circuit runs on-chain: same game, real wallet, BYTES with teeth.`,
  skip: `Skip tour`,
};

// ---- state (localStorage 'pgp-tut' = { step, done, flags }) ----
const TUT = {
  step: null, done: true, flags: {}, moodHold: false, _sticky: false, _cur: null,
  get active() { return !this.done; },
  load() {
    let s = {}; try { s = JSON.parse(localStorage.getItem('pgp-tut')) || {}; } catch (e) {}
    this.done = !!s.done; this.step = s.step || null; this.flags = s.flags || {};
  },
  save() {
    try { localStorage.setItem('pgp-tut', JSON.stringify({ step: this.step, done: this.done, flags: this.flags })); } catch (e) {}
  },
  init() {
    this.load();
    if (this.done) return;   // finished/skipped → the layer never mounts (zero footprint)
    tutInjectCss();
    window.addEventListener('resize', tutReposition);
    window.addEventListener('scroll', tutReposition, true);
    // a fresh visit sits at T0 (the hatch modal) until the pet hatches
    if (!this.step) { this.step = 'T0'; this.save(); }
    // resume an in-progress tour after a reload
    if (this.step === 'T6') tutSignpost();
    else if (this.step !== 'T0') tutRefreshSoon();
  },
  goto(step) { this._sticky = false; this.step = step; this.save(); tutRefreshSoon(); },
  end() {
    this.done = true; this._sticky = false; this.save();
    if (this.moodHold) { this.moodHold = false; try { renderPetPanel(); } catch (e) {} }
    tutHide(); tutDimTabs(null);
  },
};
// Top-level `const` is not attached to `window` in a classic script, so publish
// TUT explicitly — the moodline guard in renderPetPanel and closeModal read it
// as `window.TUT` and would otherwise never see it.
window.TUT = TUT;

// tutEvent — the single advance channel. A no-op unless the tour is live AND the
// named action matches the current step, so scattered call sites stay cheap and
// safe to fire unconditionally.
function tutEvent(name, data = {}) {
  if (!TUT.active) return;
  const s = TUT.step;
  if (name === 'hatched' && s === 'T0') return TUT.goto('T1a');
  if (name === 'feed' && s === 'T2') return TUT.goto('T3');
  if (name === 'trained' && s === 'T3') { TUT.flags.trainDelta = data.dStates; return TUT.goto('T4'); }
  if (name === 'raced' && s === 'T4') { TUT.flags.raceWon = !!data.won; TUT.save(); return TUT.goto('T5'); }
  if (name === 'spent' && s === 'T5') { TUT.step = 'T6'; TUT.save(); return tutSignpost(); }
}

// First-visit one-liners for PARLOR / ARENA / BUILD (once each; survive the tour).
function tutOneLiner(tab) {
  const line = tab === 'parlor' ? STORY.parlorLine : tab === 'arena' ? STORY.arenaLine
    : tab === 'build' ? STORY.buildLine : null;
  if (!line) return;
  const key = tab + 'Seen';
  if (TUT.flags[key]) return;
  TUT.flags[key] = true; TUT.save();
  toast(line, 5200);
}

let _tutTimer = null;
function tutRefreshSoon() { clearTimeout(_tutTimer); _tutTimer = setTimeout(tutRefresh, 60); }

// Decide what mark (if any) the current step wants right now, given the live DOM.
function tutRefresh() {
  if (!TUT.active) return tutHide();
  if (TUT._sticky) return;                                             // a callout owns the screen
  if ($('modalOverlay').classList.contains('show')) return tutHide();  // never fight a modal
  const s = TUT.step;

  // T1 pet-card steps override the moodline so the pet visibly "reacts".
  const inT1 = s === 'T1a' || s === 'T1b' || s === 'T1c';
  if (inT1) TUT.moodHold = true;
  else if (TUT.moodHold) { TUT.moodHold = false; try { renderPetPanel(); } catch (e) {} }

  tutDimTabs(s === 'T4' ? 'league' : s === 'T5' ? 'garage' : null);
  const bar = (id) => { const f = $(id); return f ? f.closest('.bar') : null; };

  if (s === 'T1a') { tutMood(STORY.react1); return tutShow('#moodLine', STORY.t1mood, { next: 'T1b' }); }
  if (s === 'T1b') { tutMood(STORY.react2); return tutShow(bar('bellyFill'), STORY.t1full, { next: 'T1c' }); }
  if (s === 'T1c') { tutMood(STORY.react3); return tutShow([bar('brainFill'), bar('confFill')], STORY.t1iq, { next: 'T2' }); }
  if (s === 'T2') {
    // A fresh pet is full and has 0 BYTES (snacks cost BYTES you win racing), so
    // Feed is disabled — offer an honest "proceed" instead of dead-ending; a pet
    // that CAN feed advances on the real action, per spec.
    const fb = $('feedBtn');
    return (fb && !fb.disabled)
      ? tutShow('#feedBtn', STORY.t2, {})
      : tutShow('#feedBtn', STORY.t2full, { next: 'T3' });
  }
  if (s === 'T3') return tutShow('#trainBtn', STORY.t3, {});
  if (s === 'T4') {
    // A replay on TRACK means the race is already happening — re-showing the
    // "Open LEAGUE" mark mid-race reads as a rewind. Stay quiet till it ends.
    if (R && $('tabBtn-race').classList.contains('active')) return tutHide();
    const onLeague = $('tabBtn-league').classList.contains('active');
    const raceBtn = document.querySelector('[data-race="0"]');
    if (onLeague && raceBtn) return tutShow(raceBtn, STORY.s3 + '<div style="margin-top:10px">' + STORY.t4 + '</div>', {});
    return tutShow('#tabBtn-league', STORY.t4open, {});
  }
  if (s === 'T5') {
    const lead = TUT.flags.raceWon === true ? STORY.t4win : TUT.flags.raceWon === false ? STORY.t4lose : '';
    return tutShow('#tabBtn-garage', lead + STORY.t5, { skipStep: 'T6' });
  }
  tutHide();
}

// The green-arrow callout, fired from the training replay. Sticky so tutRefresh
// (e.g. a modal closing underneath) can't yank it away mid-replay.
function tutTrainCallout() {
  if (!TUT.active || TUT.flags.sawTrainOverlay || !$('overlayBtn')) return;
  TUT.flags.sawTrainOverlay = true; TUT.save();
  TUT._sticky = true;
  tutShow('#overlayBtn', STORY.t3overlay, { dismiss: true });
}

function tutMood(html) { const e = $('moodLine'); if (e) e.innerHTML = html; }

function tutDimTabs(target) {
  for (const n of ['league', 'garage', 'parlor', 'race', 'arena', 'boards', 'build']) {
    const b = $('tabBtn-' + n); if (b) b.classList.toggle('tutDim', !!target && n !== target);
  }
}

// ---- coach-mark rendering (spotlight cutout + tooltip) ----
function tutResolve(a) {
  if (!a) return [];
  if (Array.isArray(a)) return a.map(tutResolve).flat();
  if (typeof a === 'string') { const e = document.querySelector(a); return e ? [e] : []; }
  return [a];
}
function tutUnionRect(els) {
  let x0 = 1e9, y0 = 1e9, x1 = -1e9, y1 = -1e9;
  for (const e of els) { const r = e.getBoundingClientRect(); x0 = Math.min(x0, r.left); y0 = Math.min(y0, r.top); x1 = Math.max(x1, r.right); y1 = Math.max(y1, r.bottom); }
  return { left: x0, top: y0, width: x1 - x0, height: y1 - y0, bottom: y1 };
}
function tutShow(anchor, html, opts = {}) {
  if (!TUT.active) return;
  const els = tutResolve(anchor);
  if (!els.length || els.some(e => e.getBoundingClientRect().width === 0)) return tutHide();
  TUT._cur = { anchor, html, opts };
  const r = tutUnionRect(els), pad = 6;
  let hole = $('tutHole');
  if (!hole) { hole = el('<div id="tutHole"></div>'); document.body.appendChild(hole); }
  hole.style.left = (r.left - pad) + 'px'; hole.style.top = (r.top - pad) + 'px';
  hole.style.width = (r.width + pad * 2) + 'px'; hole.style.height = (r.height + pad * 2) + 'px';
  hole.style.display = '';
  let tip = $('tutTip');
  if (!tip) { tip = el('<div id="tutTip"></div>'); document.body.appendChild(tip); }
  const gotIt = opts.next || opts.dismiss;
  tip.innerHTML = `<div class="tutBody">${html}</div>
    <div class="tutFoot">
      ${gotIt ? `<button class="tutNext">Got it →</button>` : ''}
      ${opts.skipStep ? `<button class="tutStep">I'll spend later →</button>` : ''}
      <a class="tutSkip">${STORY.skip}</a>
    </div>`;
  const nb = tip.querySelector('.tutNext');
  if (nb) nb.onclick = () => { SND.click(); if (opts.next) TUT.goto(opts.next); else { TUT._sticky = false; tutHide(); tutRefreshSoon(); } };
  const sb = tip.querySelector('.tutStep');
  if (sb) sb.onclick = () => { SND.click(); TUT.step = opts.skipStep; TUT.save(); opts.skipStep === 'T6' ? tutSignpost() : tutRefreshSoon(); };
  tip.querySelector('.tutSkip').onclick = () => { SND.click(); TUT.end(); };
  tip.style.display = '';
  tutPlace(tip, r);
}
function tutPlace(tip, r) {
  tip.style.left = '-9999px'; tip.style.top = '0px';          // measure off-screen first
  const tw = tip.offsetWidth, th = tip.offsetHeight, vw = innerWidth, vh = innerHeight;
  let top = r.bottom + 12;
  if (top + th > vh - 8) top = Math.max(8, r.top - th - 12);
  let left = Math.max(8, Math.min(r.left + r.width / 2 - tw / 2, vw - tw - 8));
  tip.style.left = left + 'px'; tip.style.top = top + 'px';
}
function tutHide() { const h = $('tutHole'), t = $('tutTip'); if (h) h.style.display = 'none'; if (t) t.style.display = 'none'; TUT._cur = null; }
function tutReposition() {
  if (TUT.active && TUT._cur) { const c = TUT._cur; tutShow(c.anchor, c.html, c.opts); }
}

// T6 signpost — the goals board that closes the tour (a modal, not a coach mark).
// The three goals are live quests: they render with their current done-state
// here and keep tracking on the Signpost card in BOARDS after the tour ends.
function tutSignpost() {
  const demo = !!window.NET_LABEL;
  showModal(`
    <h2>${STORY.t6title}</h2>
    <div class="sub">${STORY.t6body}</div>
    <div style="margin-top:14px;display:grid;gap:0">
      ${QUESTS.map(q => questLineHTML(q)).join('')}
    </div>
    <div class="sub" style="margin-top:10px">The Signpost on <b>BOARDS</b> keeps score. Each goal earns a crest.</div>
    ${demo ? `<div class="sub" style="margin-top:14px;border-left:3px solid var(--amber);padding-left:10px">${STORY.exitCta}</div>` : ''}
    <div class="modalBtns">
      ${demo ? `<button class="btn ghost" id="tutGoChain">⛓ Go on-chain</button>` : ''}
      <button class="btn mint" id="tutDone">Let's go 🏁</button></div>`, false);
  const gc = $('tutGoChain');
  if (gc) gc.onclick = () => { SND.click(); TUT.end(); goOnChainModal(); };
  $('tutDone').onclick = () => { SND.click(); TUT.end(); closeModal(); };
}

// Demo-only hand-off to the real build (the DEMO header pill opens this).
function goOnChainModal() {
  showModal(`
    <h2>⛓ Go on-chain</h2>
    <div class="sub">${STORY.exitCta}</div>
    <div class="modalBtns">
      <button class="btn ghost" id="mStayDemo">Keep sandboxing</button>
      <button class="btn mint" id="mGoChain">Take me there ⛓</button>
    </div>`);
  $('mStayDemo').onclick = () => { SND.click(); closeModal(); };
  $('mGoChain').onclick = () => { SND.click(); location.href = '../ui/'; };
}

function tutInjectCss() {
  if ($('tutCss')) return;
  const s = document.createElement('style'); s.id = 'tutCss';
  s.textContent = `
    #tutHole { position: fixed; z-index: 45; border-radius: 12px; pointer-events: none;
      box-shadow: 0 0 0 9999px rgba(5,8,20,.72), 0 0 0 1px var(--mint) inset; transition: all .18s ease; }
    #tutTip { position: fixed; z-index: 46; width: min(300px, 92vw); background: var(--card2);
      border: 1px solid var(--line); border-radius: 12px; box-shadow: var(--shadow);
      padding: 14px 15px; font-size: 13.5px; line-height: 1.5; color: var(--ink); }
    #tutTip .tutBody b { color: var(--amber); }
    #tutTip .tutBody code { background: #0d1430; border: 1px solid var(--line); border-radius: 6px; padding: 1px 6px; }
    #tutTip .tutFoot { display: flex; align-items: center; gap: 10px; margin-top: 12px; }
    #tutTip .tutNext, #tutTip .tutStep { border: none; border-radius: 9px; padding: 7px 13px; font-weight: 800;
      font-size: 12.5px; cursor: pointer; font-family: inherit; }
    #tutTip .tutNext { background: var(--mint); color: #0b1020; }
    #tutTip .tutStep { background: var(--card); color: var(--ink-dim); border: 1px solid var(--line); }
    #tutTip .tutSkip { margin-left: auto; color: var(--ink-dim); font-size: 11.5px; cursor: pointer; text-decoration: underline; }
    #tutTip .tutSkip:hover { color: var(--ink); }
    .tab.tutDim { opacity: .35; transition: opacity .15s ease; }`;
  document.head.appendChild(s);
}

// ============================================================================
// QUESTS — the T6 signpost goals, grown into a live system.
//   One registry, one storage key, one event channel (the tutEvent pattern):
//   • Add a quest HERE, then either give it `ev` and fire questEvent('<ev>')
//     at the real action site (cheap, fire-and-forget, safe to call always),
//     or give it `sweep` — a predicate over live state (PROG etc.), re-checked
//     at boot and after ladder races, so on-chain progress earns retroactive
//     credit on any device.
//   • Rewards are cosmetic CRESTS only. The UI layer can't mint BYTES in the
//     on-chain build (every BYTES move is a contract tx) and a demo-only purse
//     would fork the two builds — sinks stay sinks, crests are bragging rights.
// localStorage 'pgp-quests' = { done: { id: ts } } — same shape family as
// 'pgp-tut'; /ui/ and /demo/ share the origin, so crests carry across builds.
// ============================================================================
const QUESTS = [
  { id: 'street', title: `Reach <b>Street Sprint</b>`, hint: `win the Rookie Cup`,
    badge: '🛣️', badgeName: 'Street Legal', mod: 'flames',
    sweep: () => PROG && (PROG.trophies[0] || 0) >= 1 },
  { id: 'daily',  title: `Beat the <b>Daily</b> maze`, hint: `same maze for everyone`,
    badge: '🗓️', badgeName: 'Maze du Jour', mod: 'trail',
    ev: 'dailyCleared' },
  { id: 'ghost',  title: `Peek at the <b>Ghost</b> in the Arena`, hint: `it learns from everyone`,
    badge: '👁️', badgeName: 'Ghost Spotter', mod: 'glow',
    ev: 'arenaPeek' },
  { id: 'ghostWin', title: `Beat the <b>Ghost</b>`, hint: `outrace the champion brain`,
    badge: '👻', badgeName: 'Ghost Writer', mod: 'phantom',
    ev: 'ghostBeaten' },
  { id: 'paint', title: `Buy a <b>paint job</b>`, hint: `the Paint Bay takes BYTES`,
    badge: '🎨', badgeName: 'Fresh Coat', mod: 'wax',
    ev: 'painted' },
  { id: 'duelist', title: `Win a <b>duel</b>`, hint: `head to head, winner takes the stake`,
    badge: '⚔️', badgeName: 'Duelist', mod: 'sparks',
    ev: 'duelWon' },
  { id: 'community', title: `Clear a <b>community circuit</b>`, hint: `someone built that maze`,
    badge: '🔧', badgeName: 'Road Tripper', mod: 'stripes',
    ev: 'communityCleared' },
  { id: 'breeder', title: `Breed a <b>new runner</b>`, hint: `instinct passes down`,
    badge: '🧬', badgeName: 'Bloodline Keeper', mod: 'shine',
    ev: 'bred' },
  { id: 'streak', title: `Take a <b>3-win streak</b>`, hint: `keep the fire lit`,
    badge: '🔥', badgeName: 'Hot Streak', mod: 'afterburner',
    sweep: () => PET && (PET.streak || 0) >= 3 },
  { id: 'legend', title: `Win the <b>Legend Cup</b>`, hint: `the Labyrinth waits`,
    badge: '👑', badgeName: 'Maze Master', mod: 'aura',
    sweep: () => PROG && (PROG.trophies[4] || 0) >= 1 },
];

const QST = {
  done: {},
  load() { try { this.done = (JSON.parse(localStorage.getItem('pgp-quests')) || {}).done || {}; } catch (e) { this.done = {}; } },
  save() { try { localStorage.setItem('pgp-quests', JSON.stringify({ done: this.done })); } catch (e) {} },
  isDone(id) { return !!this.done[id]; },
  complete(q) {
    if (this.done[q.id]) return;
    this.done[q.id] = Date.now(); this.save();
    SND.fanfare();
    const m = q.mod && MODS.find(x => x.id === q.mod);
    toast(m
      ? `⭑ <b>${q.badgeName}</b> crest earned. <b>${m.icon} ${m.name}</b> bolted on. Tune it in the Mod Bay (GARAGE).`
      : `⭑ <b>${q.badgeName}</b> crest earned. The Signpost on BOARDS remembers.`, 6200);
    try { renderBoards(); renderGarage(); } catch (e) {}
  },
};
QST.load();

// The single advance channel — a no-op unless some quest listens for `name`.
function questEvent(name) {
  for (const q of QUESTS) if (q.ev === name && !QST.isDone(q.id)) QST.complete(q);
}
// State-predicate quests (on-chain truth like PROG.trophies) checked here.
function questSweep() {
  for (const q of QUESTS) {
    if (!q.sweep || QST.isDone(q.id)) continue;
    try { if (q.sweep()) QST.complete(q); } catch (e) {}
  }
}

// One goal line — shared by the T6 signpost modal and the BOARDS card.
function questLineHTML(q) {
  const d = QST.isDone(q.id);
  return `<div class="rewardLine"${d ? ' style="opacity:.8"' : ''}>
    <span style="${d ? 'color:var(--mint)' : ''}">${d ? '✓' : '⭑'} ${q.title}</span>
    <b style="color:${d ? 'var(--mint)' : 'var(--ink-dim)'};font-weight:${d ? 800 : 600}">${d ? `${q.badge} ${q.badgeName}` : q.hint}</b></div>`;
}
// The Signpost card at the top of BOARDS.
function questBoardHTML() {
  const doneN = QUESTS.filter(q => QST.isDone(q.id)).length;
  const foot = doneN === QUESTS.length
    ? `<div class="rec" style="color:var(--amber);margin-top:8px">👑 <b>Handler's Crest</b>: every goal on the board, cleared.</div>`
    : `<div class="rec" style="color:var(--ink-dim);margin-top:8px">${doneN}/${QUESTS.length} cleared · every crest bolts real hardware onto your runner. The 🔩 Mod Bay in GARAGE holds it.</div>`;
  return `<div class="card"><h4>🪧 The Signpost</h4>${QUESTS.map(q => questLineHTML(q)).join('')}${foot}</div>`;
}

// ============================================================================
// MOD BAY & PAINT BOOTH — earned race-day hardware + the photo-livery scanner.
//   Mods are CLIENT-SIDE cosmetics: each is unlocked by its quest's crest
//   (QST is the single source of truth, so unlocks are retroactive), toggled
//   in the GARAGE Mod Bay, and rendered as FX in drawRace()/processTickEvents.
//   Only explicit OFFs are stored ('pgp-mods'), so new unlocks light up.
//   The Scanner distills an uploaded picture into a one-off livery ON-DEVICE
//   (canvas pixel pass — nothing leaves the browser, no API, no key) and
//   stores it per-pet in 'pgp-livery'. Neither system touches BYTES or the
//   on-chain paintsOwned bitmask — the UI can't mint, so it doesn't pretend to.
// ============================================================================
const MODS = [
  { id: 'flames',      icon: '🔥', name: 'Exhaust Flares',  desc: 'open headers, amber pops' },
  { id: 'trail',       icon: '🌈', name: 'Neon Trail',      desc: 'paints the line it drives' },
  { id: 'glow',        icon: '💜', name: 'Underglow',       desc: 'parking-lot royalty' },
  { id: 'phantom',     icon: '👻', name: 'Phantom Trim',    desc: 'spectral afterimages' },
  { id: 'wax',         icon: '✨', name: 'Show Wax',        desc: 'that fresh-coat gleam' },
  { id: 'sparks',      icon: '⚡', name: 'Boost Sparks',    desc: 'boost pads throw fire' },
  { id: 'stripes',     icon: '🏁', name: 'Rally Stripes',   desc: 'twin stripes, instant pedigree' },
  { id: 'shine',       icon: '🧬', name: 'Heirloom Shine',  desc: 'the bloodline glint' },
  { id: 'afterburner', icon: '💙', name: 'Afterburner',     desc: 'flares burn blue-hot' },
  { id: 'aura',        icon: '👑', name: "Champion's Aura", desc: 'gold bleeds off the body' },
];
const MODST = {
  off: {},
  load() { try { this.off = (JSON.parse(localStorage.getItem('pgp-mods')) || {}).off || {}; } catch (e) { this.off = {}; } },
  save() { try { localStorage.setItem('pgp-mods', JSON.stringify({ off: this.off })); } catch (e) {} },
  unlocked(id) { const q = QUESTS.find(x => x.mod === id); return !!q && QST.isDone(q.id); },
  on(id) { return this.unlocked(id) && !this.off[id]; },
  toggle(id) { if (!this.unlocked(id)) return; if (this.off[id]) delete this.off[id]; else this.off[id] = 1; this.save(); },
};
MODST.load();

// ---- scanned livery, keyed per pet token ('pet' pre-token deployments)
const LIVERY = {
  all: {},
  load() { try { this.all = JSON.parse(localStorage.getItem('pgp-livery')) || {}; } catch (e) { this.all = {}; } },
  save() { try { localStorage.setItem('pgp-livery', JSON.stringify(this.all)); } catch (e) {} },
  key() { return String((typeof SELECTED !== 'undefined' && SELECTED != null) ? SELECTED : 'pet'); },
  get() { return this.all[this.key()] || null; },
  set(l) { this.all[this.key()] = l; this.save(); },
  clear() { if (this.all[this.key()]) { delete this.all[this.key()]; this.save(); } },
};
LIVERY.load();

// Decoded-wrap cache (one active skin at a time, keyed by its dataURL). Returns
// null until the Image has decoded — renderers fall back to the body color for
// a frame or two, which reads as the wrap "being applied".
const SKIN_CACHE = { url: null, img: null };
function liverySkinImg(liv) {
  if (!liv || !liv.skin) return null;
  if (SKIN_CACHE.url !== liv.skin) {
    SKIN_CACHE.url = liv.skin;
    SKIN_CACHE.img = new Image();
    SKIN_CACHE.img.src = liv.skin;
  }
  const im = SKIN_CACHE.img;
  return (im.complete && im.naturalWidth) ? im : null;
}

// ---- hosted wrap sync — membrane-app /api/game/wrap (Neon) -----------------
// On-chain build only for writes: publishing personal_signs a server-rebuilt
// message (token id + sha256(skin) + timestamp) with the anvil account, so the
// vault only accepts wraps from the pet's real key. Reads are public — that's
// the point: rivals see your wrap. Demo build never publishes (no wallet) and
// only fetches when real 0x addresses appear on the boards (i.e. never).
const WRAP_API = window.WRAP_API || 'http://localhost:3005/api/game/wrap';   // membrane-app dev port
const JPEG_URL = 'data:image/jpeg;base64,';
async function sha256hex(s) {
  const b = await crypto.subtle.digest('SHA-256', new TextEncoder().encode(s));
  return [...new Uint8Array(b)].map(x => x.toString(16).padStart(2, '0')).join('');
}
// Signs and POSTs a wrap payload (skin === '' unpublishes). Fire-and-forget
// friendly: every failure is a toast, never a throw.
async function wrapSignedPost(skin, colors) {
  if (window.NET_LABEL || !SELECTED || typeof RPC.rpc !== 'function') return false;
  try {
    const cid = parseInt(await RPC.rpc('eth_chainId', []), 16);
    const ts = Date.now();
    const hash = await sha256hex(skin);
    // Must match buildWrapMessage() in membrane-app pages/api/game/wrap.ts.
    const message = `Pocket GP wrap for pet #${SELECTED} on chain ${cid}: ${hash} @ ${ts}`;
    const hexMsg = '0x' + [...new TextEncoder().encode(message)].map(b => b.toString(16).padStart(2, '0')).join('');
    const signature = await RPC.rpc('personal_sign', [hexMsg, RPC.from]);
    const r = await fetch(WRAP_API, {
      method: 'POST', headers: { 'content-type': 'application/json' },
      body: JSON.stringify({ address: RPC.from, tokenId: String(SELECTED), skin, ts, signature, ...colors }),
    });
    const j = await r.json();
    if (j.published || j.removed) return true;
    toast(`The wrap vault balked: ${esc(j.error || 'unknown')}.`);
    return false;
  } catch (e) {
    toast('No uplink to the wrap vault. Is the app server running?');
    return false;
  }
}
async function publishWrap() {
  const liv = LIVERY.get();
  if (!liv || !liv.skin) return;
  if (await wrapSignedPost(liv.skin, { body: liv.body, accent: liv.accent, glow: liv.glow })) {
    LIVERY.set({ ...liv, synced: true });
    toast('🛰 Wrap published. Rivals will see it on the boards.');
    try { renderGarage(); } catch (e) {}
  }
}
function unpublishWrap() { wrapSignedPost('', {}); }
// Cross-device restore: a pet whose wrap lives in the vault gets dressed on
// any fresh browser at boot.
async function restoreWrapFromCloud() {
  if (window.NET_LABEL || !SELECTED || LIVERY.get()) return;
  try {
    // no-store: the boards GET is cached (max-age + s-w-r), but restore must
    // never see a stale pre-publish empty from the same URL
    const r = await fetch(`${WRAP_API}?tokens=${SELECTED}`, { cache: 'no-store' });
    const j = await r.json();
    const w = (j.wraps || []).find(x => x.tokenId === String(SELECTED));
    if (w && typeof w.skin === 'string' && w.skin.startsWith(JPEG_URL)) {
      LIVERY.set({ body: w.body, accent: w.accent, glow: w.glow, skin: w.skin, synced: true });
      toast('🛰 Wrap restored from the vault.');
      try { renderAll(); } catch (e) {}
    }
  } catch (e) { /* vault offline — localStorage still rules */ }
}
// BOARDS: rivals' published wraps as tiny chips next to their names.
const WRAP_CACHE = { map: {}, pending: false, fetched: '' };
function wrapChip(addr) {
  if (typeof addr !== 'string' || !addr.startsWith('0x')) return '';
  const s = WRAP_CACHE.map[addr.toLowerCase()];
  return s ? `<img src="${s}" style="width:18px;height:9px;border-radius:3px;margin-right:3px" title="their wrap">` : '';
}
function fetchBoardWraps() {
  const addrs = [...new Set(
    (BOARDS || []).flat().map(r => r && r.who).filter(a => typeof a === 'string' && a.startsWith('0x')).map(a => a.toLowerCase())
  )].slice(0, 24);
  const key = addrs.join(',');
  if (!key || key === WRAP_CACHE.fetched || WRAP_CACHE.pending) return;
  WRAP_CACHE.pending = true;
  fetch(`${WRAP_API}?owners=${key}`).then(r => r.json()).then(j => {
    WRAP_CACHE.pending = false; WRAP_CACHE.fetched = key;
    let fresh = 0;
    for (const w of (j.wraps || [])) {
      if (typeof w.skin === 'string' && w.skin.startsWith(JPEG_URL)) { WRAP_CACHE.map[w.ownerAddress] = w.skin; fresh++; }
    }
    if (fresh) { try { renderBoards(); } catch (e) {} }   // re-render loop guarded by `fetched`
  }).catch(() => { WRAP_CACHE.pending = false; WRAP_CACHE.fetched = key; });
}

// The Scanner: downscale to 48×48, let vivid pixels vote in 15° hue buckets.
// body = the heaviest hue, accent = the strongest distant hue, glow = the
// brightest saturated pixel. Deterministic, instant, fully on-device.
function scanImageToLivery(img) {
  const c = document.createElement('canvas'); c.width = c.height = 48;
  const x = c.getContext('2d');
  x.drawImage(img, 0, 0, 48, 48);
  const d = x.getImageData(0, 0, 48, 48).data;
  const bins = new Map();
  let bright = { v: -1, r: 0, g: 0, b: 0 };
  for (let i = 0; i < d.length; i += 4) {
    const r = d[i], g = d[i + 1], b = d[i + 2];
    const mx = Math.max(r, g, b), mn = Math.min(r, g, b), v = mx / 255, s = mx ? (mx - mn) / mx : 0;
    if (s > 0.25 && v > bright.v) bright = { v, r, g, b };
    if (s < 0.18 || v < 0.15) continue;                    // grays and shadows don't vote
    let h;
    if (mx === mn) h = 0;
    else if (mx === r) h = ((g - b) / (mx - mn) + 6) % 6;
    else if (mx === g) h = (b - r) / (mx - mn) + 2;
    else h = (r - g) / (mx - mn) + 4;
    const bin = Math.floor(h * 4) % 24;
    const w = s * v;
    const e = bins.get(bin) || { w: 0, r: 0, g: 0, b: 0 };
    e.w += w; e.r += r * w; e.g += g * w; e.b += b * w;
    bins.set(bin, e);
  }
  const ranked = [...bins.entries()].sort((a, z) => z[1].w - a[1].w);
  const hx = (e) => '#' + [e.r / e.w, e.g / e.w, e.b / e.w].map(v => Math.round(v).toString(16).padStart(2, '0')).join('');
  let body, accent;
  if (ranked.length) {
    body = hx(ranked[0][1]);
    const far = ranked.find(([bin]) => { const dd = Math.abs(bin - ranked[0][0]); return Math.min(dd, 24 - dd) >= 4; });
    accent = far ? hx(far[1]) : shade(body, 70);
  } else {
    // an all-gray picture still makes a wrap — average the pixels for the trim
    let ar = 0, ag = 0, ab = 0; const n = d.length / 4;
    for (let i = 0; i < d.length; i += 4) { ar += d[i]; ag += d[i + 1]; ab += d[i + 2]; }
    body = '#' + [ar / n, ag / n, ab / n].map(v => Math.round(v).toString(16).padStart(2, '0')).join('');
    accent = shade(body, 60);
  }
  const glow = bright.v >= 0
    ? '#' + [bright.r, bright.g, bright.b].map(v => v.toString(16).padStart(2, '0')).join('')
    : accent;
  // The WRAP: the picture itself, cover-cropped to the car's aspect and kept
  // tiny (96×48 JPEG ≈ 2-4KB) so localStorage carries it comfortably.
  const sc = document.createElement('canvas'); sc.width = 96; sc.height = 48;
  const sx2 = sc.getContext('2d');
  const iw = img.width || img.naturalWidth, ih = img.height || img.naturalHeight;
  const scale = Math.max(96 / iw, 48 / ih);
  sx2.drawImage(img, (96 - iw * scale) / 2, (48 - ih * scale) / 2, iw * scale, ih * scale);
  const skin = sc.toDataURL('image/jpeg', 0.85);
  return { body, accent, glow, skin };
}

function openPaintBooth() {
  const inp = el(`<input type="file" accept="image/*" style="display:none">`);
  inp.onchange = () => {
    const f = inp.files && inp.files[0]; if (!f) return;
    const url = URL.createObjectURL(f);
    const img = new Image();
    img.onload = () => {
      URL.revokeObjectURL(url);
      previewLivery(scanImageToLivery(img));
    };
    img.onerror = () => { URL.revokeObjectURL(url); toast(`The Scanner can't read that one.`); };
    img.src = url;
  };
  document.body.appendChild(inp); inp.click();
  setTimeout(() => inp.remove(), 120000);
}

function previewLivery(liv) {
  showModal(`
    <h2>📸 Wrap cut</h2>
    <div class="sub">The Workshop cut your picture into a full-body wrap and distilled its colors for the glow kit. Flares and trims stay earned. Those never come from a picture.</div>
    <div style="display:flex;gap:10px;justify-content:center;margin:14px 0">
      ${['body', 'accent', 'glow'].map(k => `<div style="text-align:center">
        <div style="width:54px;height:54px;border-radius:12px;background:${liv[k]};border:1px solid var(--line)"></div>
        <div class="rec" style="color:var(--ink-dim)">${k}</div></div>`).join('')}
    </div>
    <canvas id="livPrev" width="180" height="92" style="display:block;margin:0 auto"></canvas>
    <div class="modalBtns">
      <button class="btn ghost" id="mLivNo">Keep current coat</button>
      <button class="btn mint" id="mLivGo">Bolt it on 🎨</button></div>`);
  const cv = $('livPrev'), ctx = cv.getContext('2d');
  const face = () => {
    ctx.fillStyle = '#fff';
    for (const ex of [60, 120]) { ctx.beginPath(); ctx.arc(ex, 40, 11, 0, 7); ctx.fill(); }
    ctx.fillStyle = '#0b1020';
    for (const ex of [63, 123]) { ctx.beginPath(); ctx.arc(ex, 40, 5, 0, 7); ctx.fill(); }
  };
  ctx.globalAlpha = 0.35; ctx.fillStyle = liv.glow;
  ctx.beginPath(); ctx.ellipse(90, 78, 62, 9, 0, 0, 7); ctx.fill();
  ctx.globalAlpha = 1;
  ctx.fillStyle = liv.body; ctx.beginPath(); ctx.roundRect(30, 22, 120, 48, 18); ctx.fill();
  face();
  if (liv.skin) {
    const si = new Image();
    si.onload = () => {
      ctx.save();
      ctx.beginPath(); ctx.roundRect(30, 22, 120, 48, 18); ctx.clip();
      ctx.drawImage(si, 30, 22, 120, 48);
      ctx.restore();
      face();   // the runner's eyes stay on top — it wears the wrap, not the other way round
    };
    si.src = liv.skin;
  }
  $('mLivNo').onclick = () => { SND.click(); closeModal(); };
  $('mLivGo').onclick = () => {
    LIVERY.set(liv); SND.chime(); closeModal();
    toast('🎨 One-off livery bolted on. The Paint Bay can always respray stock.');
    renderAll();
  };
}

// ---- race FX pool (drawRace integrates & prunes; hard cap keeps frames cheap)
const FX_CAP = 260;
function fxPush(p) { if (R && R.fx && R.fx.length < FX_CAP) R.fx.push(p); }
function spawnSparks(cellX, cellY) {
  const cv = $('raceCanvas'); if (!cv || !R) return;
  const ts = +cv.dataset.ts, cx = (cellX + 0.5) * ts, cy = (cellY + 0.5) * ts;
  for (let i = 0; i < 14; i++) fxPush({ kind: 'spark', x: cx, y: cy,
    vx: (Math.random() - 0.5) * 5, vy: -Math.random() * 3.2, size: 1, life: 0.5 + Math.random() * 0.3 });
}
function spawnFinishPuff(snap) {
  const cv = $('raceCanvas'); if (!cv || !R) return;
  const ts = +cv.dataset.ts, cx = (snap.x + 0.5) * ts, cy = (snap.y + 0.5) * ts;
  for (let i = 0; i < 10; i++) fxPush({ kind: 'dust', x: cx, y: cy,
    vx: (Math.random() - 0.5) * 2.4, vy: -Math.random() * 2 - 0.3, size: 2 + Math.random() * 2, life: 0.7 });
}
// P2 crate smash: the crate cell bursts into tumbling plank splinters + dust.
// Called by processTickEvents as it deletes the cell from R.crateAlive, so the
// next drawRace frame already paints the cell as road under the debris.
function spawnCrateSmash(cellX, cellY) {
  const cv = $('raceCanvas'); if (!cv || !R) return;
  const ts = +cv.dataset.ts, cx = (cellX + 0.5) * ts, cy = (cellY + 0.5) * ts;
  const woods = ['#8a5a2b', '#a06a33', '#5f3d1c'];
  for (let i = 0; i < 12; i++) fxPush({ kind: 'splinter', x: cx, y: cy,
    vx: (Math.random() - 0.5) * 4.5, vy: -Math.random() * 3.5 - 0.5,
    rot: Math.random() * Math.PI, vr: (Math.random() - 0.5) * 0.5,
    size: ts * (0.08 + Math.random() * 0.1), c: pick(woods), life: 0.6 + Math.random() * 0.3 });
  for (let i = 0; i < 6; i++) fxPush({ kind: 'dust', x: cx, y: cy,
    vx: (Math.random() - 0.5) * 2, vy: -Math.random() * 1.5, size: 2.5 + Math.random() * 2.5, life: 0.6 });
}
// L2 step 2b HARVEST: a ripe plot bursts into green leaf shards + dust (reuses the
// splinter FX kind with a green palette).
function spawnHarvestBurst(cellX, cellY) {
  const cv = $('raceCanvas'); if (!cv || !R) return;
  const ts = +cv.dataset.ts, cx = (cellX + 0.5) * ts, cy = (cellY + 0.5) * ts;
  const leaves = ['#4ecb6a', '#7ff0a0', '#2e9e4e'];
  for (let i = 0; i < 10; i++) fxPush({ kind: 'splinter', x: cx, y: cy,
    vx: (Math.random() - 0.5) * 4, vy: -Math.random() * 3.2 - 0.4,
    rot: Math.random() * Math.PI, vr: (Math.random() - 0.5) * 0.5,
    size: ts * (0.06 + Math.random() * 0.08), c: pick(leaves), life: 0.55 + Math.random() * 0.3 });
}
// L2 CARRY pickup: a quick cyan sparkle + a small pop ring as the item is grabbed.
function spawnPickupPop(cellX, cellY) {
  const cv = $('raceCanvas'); if (!cv || !R) return;
  const ts = +cv.dataset.ts, cx = (cellX + 0.5) * ts, cy = (cellY + 0.5) * ts;
  for (let i = 0; i < 8; i++) fxPush({ kind: 'spark', x: cx, y: cy,
    vx: (Math.random() - 0.5) * 4, vy: -Math.random() * 3, size: 1, life: 0.4 + Math.random() * 0.25 });
  fxPush({ kind: 'ring', x: cx, y: cy, vx: 0, vy: 0, size: ts * 0.1, grow: ts * 0.06, c: '#ffd23a', lw: 2, life: 0.5 });
}
// L2 CARRY deliver: a green success ring blooms on the deposit pad.
function spawnDeliverFlash(cellX, cellY) {
  const cv = $('raceCanvas'); if (!cv || !R) return;
  const ts = +cv.dataset.ts, cx = (cellX + 0.5) * ts, cy = (cellY + 0.5) * ts;
  for (const g of [0.05, 0.09]) fxPush({ kind: 'ring', x: cx, y: cy, vx: 0, vy: 0,
    size: ts * 0.12, grow: ts * g, c: '#4ef0b2', lw: 2.5, life: 0.55 });
  for (let i = 0; i < 6; i++) fxPush({ kind: 'dust', x: cx, y: cy,
    vx: (Math.random() - 0.5) * 2, vy: -Math.random() * 2, size: 2 + Math.random() * 2, life: 0.5 });
}
// L2 RAM shove: a white impact ring + sparks at the contact cell.
function spawnRamImpact(cellX, cellY) {
  const cv = $('raceCanvas'); if (!cv || !R) return;
  const ts = +cv.dataset.ts, cx = (cellX + 0.5) * ts, cy = (cellY + 0.5) * ts;
  fxPush({ kind: 'ring', x: cx, y: cy, vx: 0, vy: 0, size: ts * 0.12, grow: ts * 0.09, c: '#ffffff', lw: 3, life: 0.4 });
  for (let i = 0; i < 10; i++) fxPush({ kind: 'spark', x: cx, y: cy,
    vx: (Math.random() - 0.5) * 6, vy: -Math.random() * 3.5, size: 1, life: 0.35 + Math.random() * 0.25 });
}

// ------------------------------------------------------------ boot
function renderAll() { renderPetPanel(); renderLeague(); renderGarage(); renderBoards(); renderBuild(); renderArena(); }
async function boot() {
  try {
    $('bootStatus').textContent = 'connecting to the chain…';
    const { addr, from } = await RPC.init();
    $('chainPill').innerHTML = window.NET_LABEL || `⛓ anvil · <b>${from.slice(0, 6)}…${from.slice(-4)}</b>`;
    // In the demo the pill doubles as the door to the real build.
    if (window.NET_LABEL) {
      const cp = $('chainPill');
      cp.style.cursor = 'pointer'; cp.title = 'Go on-chain';
      cp.onclick = () => { SND.click(); goOnChainModal(); };
    }
    $('bootStatus').textContent = 'reading tiers & tracks…';
    const n = (await RPC.call(GAME(), SEL.tierCount, [], [], ['uint']))[0];
    for (let i = 0; i < n; i++) {
      const t = await chGetTier(i);
      TIERS.push(t);
      TRACKS.push(await chGetTrack(t.trackId));
    }
    $('bootStatus').textContent = 'fetching your runner…';
    await refreshPet();
    await refreshBrain();
    await refreshBoards();
    await refreshWorkshop();
    try { await refreshArena(); } catch (e) { /* arena is optional; never block boot */ }
    $('bootScreen').style.display = 'none';
    $('mainCols').style.display = '';
    renderAll();
    questSweep();   // retroactive credit: on-chain trophies earned anywhere count here
    restoreWrapFromCloud();   // fire-and-forget: dress the pet from the vault on a fresh device
    renderRaceTabPlaceholder();
    document.querySelectorAll('.tab').forEach(btn => btn.onclick = () => {
      SND.click();
      // clicking a DIMMED tab during the on-rails tour silently ends it (no hard gates)
      if (TUT.active && btn.classList.contains('tutDim')) TUT.end();
      switchTab(btn.dataset.tab);
    });
    $('usdcPill').onclick = () => { SND.click(); openWalletModal(); };
    renderUsdcPill();
    $('feedBtn').onclick = feedPet;
    $('trainBtn').onclick = openTrainModal;
    $('renameBtn').onclick = showRename;
    $('muteBtn').onclick = () => { muted = !muted; localStorage.setItem('pgp-muted', muted ? '1' : '0'); renderPetPanel(); };
    document.addEventListener('pointerdown', () => SND.unlock(), { once: true });
    setInterval(() => { if (PET) renderPetPanel(); }, 12000); // hunger drift
    setInterval(drawPet, 33);
    TUT.init();                        // mount the tutorial layer (no-op once done)
    if (!PET.exists) showOnboarding();  // T0 hatch/intro — starts the tour on hatch

  } catch (e) {
    $('bootStatus').innerHTML = `⚠️ ${esc(e.message)}<br><br>Couldn't reach the chain. Start the local stack with <code>./run.sh</code> and reload.`;
  }
}
boot();
