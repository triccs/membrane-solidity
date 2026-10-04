import { test } from 'node:test';
import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import { readFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import { bytesToHex, hexToBytes, keccak256, keccakSponge256, selectorOf, topicOf } from '../src/sources/keccak.ts';
import { decodeAbi, decodeCall, decodeLog, encodeAbi, encodeCall, isDynamic, parseType, splitSignature, toTopic } from '../src/sources/abi.ts';
import { EV, FN } from '../src/sources/pull/selectors.ts';
import { E4_ADDRESSES, E4_MARKET_PARAMS } from '../src/sources/events.ts';
import { marketId } from '../src/sources/pull/morpho.ts';

const wamia = (p: string) => fileURLToPath(new URL(`../.cache/wamia/${p}`, import.meta.url));

test('keccak256: published vectors (empty string, "abc")', () => {
  assert.equal(keccak256(''), '0xc5d2460186f7233c927e7db2dcc703c0e500b653ca82273b7bfad8045d85a470');
  assert.equal(keccak256('abc'), '0x4e03657aea45a94fc7d47ba826c8d667c0d1e6e33a64a036ec44f58fa12d6c45');
});

test('sponge absorbs multi-block input correctly (SHA3-256 padding vs node:crypto)', () => {
  for (const n of [0, 1, 135, 136, 137, 271, 272, 273, 1000]) {
    const d = new Uint8Array(n).map((_, i) => (i * 31 + 7) % 256);
    const mine = bytesToHex(keccakSponge256(d, 0x06));
    const ref = '0x' + createHash('sha3-256').update(d).digest('hex');
    assert.equal(mine, ref, `length ${n}`);
  }
});

test('known selectors and topics (independent of this keccak)', () => {
  assert.equal(selectorOf('transfer(address,uint256)'), '0xa9059cbb');
  assert.equal(selectorOf('approve(address,uint256)'), '0x095ea7b3');
  assert.equal(selectorOf('balanceOf(address)'), '0x70a08231');
  assert.equal(selectorOf('totalSupply()'), '0x18160ddd');
  assert.equal(selectorOf('decimals()'), '0x313ce567');
  assert.equal(topicOf('Transfer(address,address,uint256)'), '0xddf252ad1be2c89b69c2b068fc378daa952ba7f163c4a11628f55a4df523b3ef');
  assert.equal(topicOf('Approval(address,address,uint256)'), '0x8c5be1e5ebec7d5bd14f71427d1e84f3dd0314c0f7b2291e5b200ac8c7c3b925');
  // Wamia: "Inferred from our own liquidator receipts" (wamia@f54a161:src/discovery/buildReplayPlan.ts:5-6)
  assert.equal(topicOf('Liquidate(bytes32,address,address,uint256,uint256,uint256,uint256,uint256)'), '0xa4946ede45d0c6f06a0f5ce92c9ad3b4751452d2fe0e25010783bcab57a67e41');
});

test('Morpho.liquidate selector matches the mainnet calldata sent to Morpho Blue in the Wamia replay plan', () => {
  const plan = JSON.parse(readFileSync(wamia('fixtures/replay-plan.json'), 'utf8')) as { to: string; input: string; kind: string }[];
  // kind "liquidation(...)" = the mainnet receipt held a Morpho Liquidate log (wamia buildReplayPlan.ts:38-44)
  const direct = plan.filter((t) => t.to.toLowerCase() === E4_ADDRESSES.morphoBlue.toLowerCase() && t.kind.startsWith('liquidation'));
  assert.equal(direct.length, 2);
  for (const t of direct) assert.equal(t.input.slice(0, 10), FN.morphoLiquidate.hash);
});

test('every hardcoded selector / topic in pull/selectors.ts equals keccak of its signature', () => {
  for (const [k, e] of Object.entries(FN)) assert.equal(selectorOf(e.sig), e.hash, `FN.${k} ${e.sig}`);
  for (const [k, e] of Object.entries(EV)) assert.equal(topicOf(e.sig), e.hash, `EV.${k} ${e.sig}`);
});

test('Morpho market id = keccak256(abi.encode(MarketParams)) reproduces both E4 ids', () => {
  assert.equal(marketId(E4_MARKET_PARAMS.usdc), E4_ADDRESSES.marketUsdc);
  assert.equal(marketId(E4_MARKET_PARAMS.usdt), E4_ADDRESSES.marketUsdt);
});

test('hex helpers', () => {
  assert.deepEqual([...hexToBytes('0x00ff10')], [0, 255, 16]);
  assert.equal(bytesToHex(new Uint8Array([1, 171])), '0x01ab');
  assert.throws(() => hexToBytes('0x123'));
  assert.equal(keccak256('0x', { hex: true }), keccak256(''));
});

test('parseType and isDynamic', () => {
  assert.deepEqual(parseType('uint'), { kind: 'uint', bits: 256 });
  assert.deepEqual(parseType('int128'), { kind: 'int', bits: 128 });
  assert.equal(parseType('(address,(uint8,bytes))[2]').kind, 'array');
  assert.equal(isDynamic(parseType('(address,uint256)')), false);
  assert.equal(isDynamic(parseType('(address,bytes)')), true);
  assert.equal(isDynamic(parseType('uint32[]')), true);
  assert.equal(isDynamic(parseType('uint32[3]')), false);
  assert.throws(() => parseType('uint7'));
  assert.throws(() => parseType('bytes33'));
  assert.deepEqual(splitSignature('f((a,b),c)'), { name: 'f', inputs: ['(a,b)', 'c'] });
});

test('ABI round trip: static types and static tuples', () => {
  const types = ['uint8', 'uint256', 'int24', 'int256', 'address', 'bool', 'bytes32', 'bytes4', '(uint128,uint128,address)'];
  const values = [
    255n, (1n << 256n) - 1n, -8_388_608n, -1n, '0x00000000000000000000000000000000000000ff', true,
    '0x' + 'ab'.repeat(32), '0xdeadbeef', [1n, 2n, '0x1111111111111111111111111111111111111111'],
  ];
  const enc = encodeAbi(types, values);
  assert.equal((enc.length - 2) / 2, 32 * (8 + 3));
  assert.deepEqual(decodeAbi(types, enc), values);
  assert.equal(encodeAbi(['int256'], [-1n]), '0x' + 'f'.repeat(64));
});

test('ABI round trip: dynamic types (arrays, bytes, string, nested tuple with bytes)', () => {
  const types = ['uint32[]', '(int128,bytes)', 'string', 'uint216[]', 'bytes', '(address,uint256)[]'];
  const values = [
    [1n, 2n, 3n], [-5n, '0xdeadbeef'], 'héllo', [], '0x', [['0x0000000000000000000000000000000000000001', 7n]],
  ];
  const enc = encodeAbi(types, values);
  assert.deepEqual(decodeAbi(types, enc), values);
});

test('ABI: matches a hand-computed encoding (f(uint32[],bytes) style head/tail)', () => {
  // abi.encode(uint256 1, uint32[] [5]) = 1 | offset 0x40 | len 1 | 5
  const enc = encodeAbi(['uint256', 'uint32[]'], [1n, [5n]]);
  assert.equal(enc, '0x' + [1n, 64n, 1n, 5n].map((x) => x.toString(16).padStart(64, '0')).join(''));
});

test('ABI: range and shape errors', () => {
  assert.throws(() => encodeAbi(['uint8'], [256n]));
  assert.throws(() => encodeAbi(['int8'], [128n]));
  assert.throws(() => encodeAbi(['address'], ['0x12']));
  assert.throws(() => encodeAbi(['bytes4'], ['0x1234']));
  assert.throws(() => encodeAbi(['uint256'], []));
  assert.throws(() => decodeAbi(['uint8'], '0x' + 'ff'.repeat(32)), /dirty/);
  assert.throws(() => decodeAbi(['address'], '0x' + 'ff'.repeat(32)), /dirty/);
  assert.throws(() => decodeAbi(['bool'], '0x' + '00'.repeat(31) + '02'));
  assert.throws(() => decodeAbi(['uint256'], '0x1234'), /past end/);
});

test('encodeCall / decodeCall on real calldata: Morpho.liquidate in the Wamia replay plan', () => {
  const plan = JSON.parse(readFileSync(wamia('fixtures/replay-plan.json'), 'utf8')) as { to: string; input: string }[];
  const tx = plan.find((t) => t.input.startsWith(FN.morphoLiquidate.hash))!;
  const [params, borrower, seized, shares, data] = decodeCall(FN.morphoLiquidate.sig, tx.input) as [unknown[], string, bigint, bigint, string];
  assert.deepEqual(params, [
    E4_MARKET_PARAMS.usdc.loanToken.toLowerCase(), E4_MARKET_PARAMS.usdc.collateralToken.toLowerCase(),
    E4_MARKET_PARAMS.usdc.oracle.toLowerCase(), E4_MARKET_PARAMS.usdc.irm.toLowerCase(), E4_MARKET_PARAMS.usdc.lltvWad,
  ]);
  assert.match(borrower, /^0x[0-9a-f]{40}$/);
  assert.ok((seized === 0n) !== (shares === 0n), 'exactly one of seizedAssets / repaidShares is zero (Morpho.sol:356)');
  assert.equal(data, '0x');
  // re-encoding reproduces the calldata byte for byte
  assert.equal(encodeCall(FN.morphoLiquidate.sig, [params as never, borrower, seized, shares, data]), tx.input.toLowerCase());
  assert.throws(() => decodeCall('price()', tx.input), /selector/);
});

test('decodeLog: indexed and data fields of a Morpho Liquidate log', () => {
  const params = [
    { type: 'bytes32', name: 'id', indexed: true }, { type: 'address', name: 'caller', indexed: true },
    { type: 'address', name: 'borrower', indexed: true }, { type: 'uint256', name: 'repaidAssets', indexed: false },
    { type: 'uint256', name: 'repaidShares', indexed: false }, { type: 'uint256', name: 'seizedAssets', indexed: false },
    { type: 'uint256', name: 'badDebtAssets', indexed: false }, { type: 'uint256', name: 'badDebtShares', indexed: false },
  ];
  const log = {
    address: E4_ADDRESSES.morphoBlue, blockNumber: '0x1',
    topics: [EV.morphoLiquidate.hash, E4_ADDRESSES.marketUsdc, toTopic('0x51a453d677396f62fbb1dff9925a205fa96fab5e'), toTopic('0x1929d726442305465f7d0996be32c71ba2b5f45a')],
    data: encodeAbi(['uint256', 'uint256', 'uint256', 'uint256', 'uint256'], [10n, 20n, 30n, 0n, 0n]),
  };
  const d = decodeLog('Liquidate', params, log);
  assert.equal(d.id, E4_ADDRESSES.marketUsdc);
  assert.equal(d.borrower, '0x1929d726442305465f7d0996be32c71ba2b5f45a');
  assert.equal(d.repaidAssets, 10n);
  assert.equal(d.seizedAssets, 30n);
  assert.throws(() => decodeLog('Liquidate', params, { ...log, topics: [EV.erc20Transfer.hash, ...log.topics.slice(1)] }), /topic0/);
});
