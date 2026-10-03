#!/usr/bin/env node
'use strict';
// NN-FOAL TWIN PIN (research/nn-breeding.md §0.5): the foal Breeding.breed
// makes from two Genesis NN starters, computed on the byte-exact twin
// (demo/engine.js ENGINE.chain, DemoParity-pinned), for the exact on-chain
// scenario of test/BreedingNN.t.sol:
//   founder lines imported from script/data/genesis-stars.json;
//   PLAYER mints starter #1 (line A) and #2 (line B) through Genesis
//     (seed = keccak("Genesis.starter", player, id, line): setBrainKind + breedBrains(line, line, id, seed, 15, 100));
//   PLAYER breeds stud #1 x dam #2 -> child #3 at a block whose parent hash is
//     pinned (vm.setBlockhash), seed = keccak(blockhash(n-1), stud, dam, child, player):
//     setBrainKind(child, kind, seed) + breedBrains(stud, dam, child, seed, 15, 40).
// Prints keccak256(abi.encode(uint256[] words)) of the foal for each case.
//   node scripts/nn-foal-fixture.js
const path = require('path');
const fs = require('fs');
const ROOT = path.join(__dirname, '..');
const C = require(path.join(ROOT, 'demo/engine.js')).chain;

const STARS = JSON.parse(fs.readFileSync(path.join(ROOT, 'script/data/genesis-stars.json'), 'utf8'));
const LINES = ['ladder', 'ring', 'balanced'];
const PLAYER = 0xB0Bn;
const PARENT_HASH = BigInt('0x' + 'ab'.repeat(32)); // the pinned blockhash(n - 1)

function packed(parts) {
  const out = [];
  for (const [t, v] of parts) {
    if (t === 'str') for (const ch of Buffer.from(v, 'utf8')) out.push(ch);
    else if (t === 'addr') { const hx = BigInt(v).toString(16).padStart(40, '0'); for (let i = 0; i < 40; i += 2) out.push(parseInt(hx.slice(i, i + 2), 16)); }
    else {
      const n = { u8: 1, u32: 4, u256: 32, b32: 32 }[t];
      let x = BigInt.asUintN(n * 8, BigInt(v)); const tmp = [];
      for (let i = 0; i < n; i++) { tmp.unshift(Number(x & 0xFFn)); x >>= 8n; }
      out.push(...tmp);
    }
  }
  return Uint8Array.from(out);
}
const kec = (parts) => BigInt(C.toHex(C.keccak256(packed(parts))));
const u32 = (x) => Number(BigInt(x) & 0xFFFFFFFFn);
function abiWordsHash(words) {
  const parts = [['u256', 32], ['u256', words.length]].concat(words.map(w => ['u256', BigInt(w)]));
  return '0x' + kec(parts).toString(16).padStart(64, '0');
}

function scenario(lineA, lineB) {
  const E = C.createEngine();
  for (let l = 0; l < 3; l++) {
    const id = 0x57A00001n + BigInt(l);
    E.setBrainKind(id, STARS[LINES[l]].kind, 1);
    E.setNNBrainWeights(id, STARS[LINES[l]].words.map(BigInt));
  }
  const starter = (id, line) => {
    const seed = u32(kec([['str', 'Genesis.starter'], ['addr', PLAYER], ['u256', id], ['u8', line]]));
    const fid = 0x57A00001n + BigInt(line);
    E.setBrainKind(BigInt(id), E.getNNBrain(fid).kind, seed);
    E.breedBrains(fid, fid, BigInt(id), seed, 15, 100);
  };
  starter(1, lineA);
  starter(2, lineB);
  const seed = u32(kec([['b32', PARENT_HASH], ['u256', 1], ['u256', 2], ['u256', 3], ['addr', PLAYER]]));
  E.setBrainKind(3n, E.getNNBrain(1n).kind, seed);
  E.breedBrains(1n, 2n, 3n, seed, 15, 40);
  const foal = E.getNNBrain(3n);
  return { kind: foal.kind, words: foal.words.length, hash: abiWordsHash(foal.words), seed };
}

for (const [a, b] of [[0, 0], [0, 1]]) {
  const r = scenario(a, b);
  console.log(`${LINES[a]} x ${LINES[b]}: kind ${r.kind} words ${r.words} seed ${r.seed} hash ${r.hash}`);
}
