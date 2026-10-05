// The owner's raw Oct 10 pull vs the live E1 chain pull (calibration/oct10Crosscheck.ts): the joins, the exact raw
// integers, and the named rules that account for every difference. Negative controls show a changed owner value, a
// missing chain row and a mislabeled feed are caught.

import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { join } from 'node:path';

import {
  CROSSCHECK_FILE,
  OWNER_FEED_TO_CHAIN,
  crossAave,
  crossMorpho,
  crossRounds,
  crosscheckJson,
  crosscheckOct10,
} from '../src/calibration/oct10Crosscheck.ts';
import { GATE1_OUT_DIR } from '../src/calibration/censusData.ts';
import { chainSaltSource, loadChainTable } from '../src/sources/chain.ts';
import { DEV_SALT } from '../src/sources/util.ts';
import { loadOct10Aave, loadOct10Morpho, loadOct10Rounds } from '../src/sources/oct10.ts';

const x = crosscheckOct10({ prices: null });

test('the chain pull hashes wallets with the dev salt, so owner addresses are compared through it', () => {
  assert.equal(chainSaltSource('e1'), 'dev');
  assert.equal(x.salt.walletsCompared, true);
});

test('Aave mainnet: 902 owner rows join 902 chain rows by (tx_hash, log_index), none left over', () => {
  assert.equal(x.aave.ownerRows, 3111);
  assert.deepEqual(x.aave.ownerByChain, { arbitrum: 938, mainnet: 902, optimism: 801, base: 470 });
  assert.equal(x.aave.join.owner, 902);
  assert.equal(x.aave.join.chain, 902);
  assert.equal(x.aave.join.matched, 902);
  assert.equal(x.aave.join.ownerOnly.count, 0);
  assert.equal(x.aave.join.chainOnly.count, 0);
});

test('Aave: raw integers, users, liquidators, assets and USD totals are identical on every matched row', () => {
  for (const f of ['block_number', 'ts', 'user', 'liquidator', 'collateral_asset', 'debt_asset', 'collateral_symbol', 'debt_symbol',
    'debt_to_cover_raw', 'liquidated_collateral_raw', 'receive_atoken', 'total_collateral_base_usd', 'total_debt_base_usd']) {
    const t = x.aave.fields[f]!;
    assert.equal(t.compared, 902, f);
    assert.equal(t.equal, 902, f);
  }
});

test('Aave: the pre-position differences are the owner netting earlier same-block liquidations, checked row by row', () => {
  const d = x.aave.fields.pre_debt_raw!, c = x.aave.fields.pre_collateral_raw!;
  assert.equal(d.equal + (d.explained.owner_nets_earlier_same_block_repaid_debt ?? 0), 902);
  assert.equal(d.explained.owner_nets_earlier_same_block_repaid_debt, 37);
  assert.equal(c.equal + (c.explained.owner_nets_earlier_same_block_seized_collateral ?? 0), 902);
  assert.equal(c.explained.owner_nets_earlier_same_block_seized_collateral, 36);
  assert.equal(x.aave.fields['prior_same_block_seized_raw (chain) = Σ earlier same-block seizures']!.equal, 902);
  assert.equal(x.aave.fields.health_factor!.unexplained, 0);
  assert.equal(x.aave.fields.health_factor!.equal + (x.aave.fields.health_factor!.explained.float_formatting_of_the_same_wad ?? 0), 902);
  // intra_block_seq: two definitions, each holding on every row of its own file.
  assert.deepEqual(x.aave.intraBlockSeq, { ownerPerBlockUserDebtAsset: 3111, ownerRows: 3111, chainPerBlockUser: 902, chainRows: 902 });
  assert.equal(x.aave.fields.intra_block_seq!.equal, 894);
});

test('Morpho mainnet: 247 match exactly; the 21 owner-only rows lie outside the chain pull block window', () => {
  const j = x.morpho.join;
  assert.deepEqual(x.morpho.ownerByChain, { base: 618, mainnet: 268 });
  assert.deepEqual(x.morpho.chainWindow, { from: 23549570, to: 23552570 });
  assert.equal(j.owner, 268);
  assert.equal(j.chain, 247);
  assert.equal(j.matched, 247);
  assert.equal(j.chainOnly.count, 0);
  assert.equal(j.ownerOnly.count, 21);
  assert.deepEqual(j.ownerOnly.byReason, { outside_chain_pull_block_window: 21 });
  for (const [f, t] of Object.entries(x.morpho.fields)) assert.equal(t.equal, 247, f);
});

test('Chainlink: 343 rounds match by (feed, round_id) = (aggregator, agg_round_id); raw answers exact', () => {
  const c = x.chainlink;
  assert.equal(c.join.matched, 343);
  assert.equal(c.join.ownerOnly.count, 0);
  assert.equal(c.join.chainOnly.count, 0);
  assert.deepEqual(c.roundIdDecomposes, { rows: 343, ok: 343 });
  assert.equal(c.feedLabel.ok, 343);
  assert.equal(c.feedLabel.labels['wstETH/ETH'], 'STETH / ETH', 'the owner\'s wstETH/ETH label is the STETH/ETH market feed');
  for (const f of ['block_number', 'log_index', 'tx_hash', 'answer (raw int)', 'decimals', 'updated_at_ts (= chain updatedAt)']) {
    assert.equal(c.fields[f]!.equal, 343, f);
  }
  assert.equal(c.fields.answer_float!.unexplained, 0);
});

test('no unexplained difference anywhere', () => {
  assert.equal(x.unexplained, 0);
});

test('matched is not equal: rows equal in every field vs rows that differ only by a named rule (row-level tally)', () => {
  // Aave: 45 rows differ in pre_debt_raw (37), pre_collateral_raw (36) or intra_block_seq (8); with health_factor's 50
  // float-format rows, 94 of the 902 matched rows differ in some field, each by a named rule.
  assert.deepEqual(x.aave.rows, { compared: 902, allFieldsEqual: 808, differByNamedRule: 94, unexplained: 0 });
  assert.deepEqual(x.morpho.rows, { compared: 247, allFieldsEqual: 247, differByNamedRule: 0, unexplained: 0 });
  assert.deepEqual(x.chainlink.rows, { compared: 343, allFieldsEqual: 340, differByNamedRule: 3, unexplained: 0 });
  assert.ok(x.conclusion.some((l) => l.includes('Matched rows: 808/902 equal in every field, 94 differ only by a named rule')));
});

test('census seeds (prices-1m.json minute 0) equal the chain seed at the grid precision', () => {
  const full = crosscheckOct10();
  assert.equal(full.chainlink.seeds.length, 3);
  for (const s of full.chainlink.seeds) assert.ok(s.equalAtGridDecimals, `${s.feed} ${s.census} vs ${s.chainSeed}`);
  const committed = readFileSync(join(GATE1_OUT_DIR, CROSSCHECK_FILE), 'utf8');
  assert.equal(committed, crosscheckJson(full), `${CROSSCHECK_FILE} is current (re-run node src/calibration/oct10Crosscheck.ts)`);
});

// ------------------------------------------------------------------------------------------- negative controls

test('negative control: one owner raw integer off by one wei is unexplained', () => {
  const owner = loadOct10Aave().map((r, i) => (i === 1 ? { ...r, debt_to_cover_raw: r.debt_to_cover_raw + 1n } : r));
  const mainnetIdx = loadOct10Aave().findIndex((r) => r.chain === 'mainnet');
  const owner2 = loadOct10Aave().map((r, i) => (i === mainnetIdx ? { ...r, debt_to_cover_raw: r.debt_to_cover_raw + 1n } : r));
  const chain = loadChainTable('e1', 'aave_liquidations');
  assert.equal(crossAave(owner, chain, DEV_SALT, {}).fields.debt_to_cover_raw!.unexplained, 0, 'an L2 row is not joined');
  const a2 = crossAave(owner2, chain, DEV_SALT, {});
  const t = a2.fields.debt_to_cover_raw!;
  assert.equal(t.unexplained, 1);
  assert.equal(t.firstUnexplained.length, 1);
  // The row tally moves that row out of the equal/rule counts into unexplained.
  assert.equal(a2.rows.unexplained, 1);
  assert.equal(a2.rows.allFieldsEqual + a2.rows.differByNamedRule, 901);
});

test('negative control: a pre-debt that nets the wrong amount is not explained', () => {
  const chain = loadChainTable('e1', 'aave_liquidations');
  const keys = new Set(chain.map((c) => `${c.tx_hash}:${c.log_index}`));
  const owner = loadOct10Aave();
  const base = crossAave(owner, chain, DEV_SALT, {}).fields.pre_debt_raw!;
  const idx = owner.findIndex((r) => r.chain === 'mainnet' && keys.has(`${r.tx_hash}:${r.log_index}`) &&
    chain.find((c) => c.tx_hash === r.tx_hash && c.log_index === r.log_index)!.pre_debt_vtoken_raw !== r.pre_debt_raw.toString());
  assert.ok(idx >= 0);
  const bad = owner.map((r, i) => (i === idx ? { ...r, pre_debt_raw: r.pre_debt_raw - 1n } : r));
  const t = crossAave(bad, chain, DEV_SALT, {}).fields.pre_debt_raw!;
  assert.equal(t.unexplained, base.unexplained + 1);
});

test('negative control: a chain row the owner lacks, inside its block range, is chain-only and missing, not windowed', () => {
  const chain = loadChainTable('e1', 'morpho_liquidations');
  const owner = loadOct10Morpho();
  const drop = chain[5]!;
  const owner2 = owner.filter((r) => !(r.tx_hash === drop.tx_hash && r.log_index === drop.log_index));
  const j = crossMorpho(owner2, chain, DEV_SALT, {}).join;
  assert.equal(j.chainOnly.count, 1);
  assert.deepEqual(j.chainOnly.byReason, { missing_from_owner_pull: 1 });
  const chain2 = chain.filter((c) => c !== drop);
  const j2 = crossMorpho(owner, chain2, DEV_SALT, {}).join;
  assert.equal(j2.ownerOnly.byReason.missing_from_chain_pull, 1, 'an owner row inside the chain window that the chain lacks');
});

test('negative control: a relabeled feed or a wrong round id is caught', () => {
  const chain = loadChainTable('e1', 'chainlink_rounds');
  const rounds = loadOct10Rounds();
  const relabel = rounds.map((r, i) => (i === 0 ? { ...r, feed: 'ETH/USD' } : r));
  assert.equal(crossRounds(relabel, chain, null, {}).feedLabel.ok, 342);
  const badId = rounds.map((r, i) => (i === 0 ? { ...r, round_id: r.round_id + 1n } : r));
  assert.equal(crossRounds(badId, chain, null, {}).roundIdDecomposes.ok, 342);
  assert.equal(OWNER_FEED_TO_CHAIN['wstETH/ETH'], 'STETH / ETH');
});
