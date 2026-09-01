'use strict';
/* ============================================================================
   Minimal JSON-RPC + ABI layer for the Pocket GP UI.
   No wallet, no libraries: talks to a local anvil node using its unlocked
   account via eth_sendTransaction. Selectors are precomputed with `cast sig`
   (see selectors below) so no keccak implementation is needed in-browser.
   ========================================================================== */
const RPC = (() => {
  let URL = 'http://127.0.0.1:8547';
  let FROM = null;          // anvil account[0], fetched at init
  let ADDR = {};            // deployment addresses

  let idc = 1;
  async function rpc(method, params) {
    const res = await fetch(URL, {
      method: 'POST', headers: { 'content-type': 'application/json' },
      body: JSON.stringify({ jsonrpc: '2.0', id: idc++, method, params }),
    });
    const j = await res.json();
    if (j.error) throw new Error(method + ': ' + (j.error.message || JSON.stringify(j.error)));
    return j.result;
  }

  // ---------------------------------------------------------------- encoding
  const strip = (h) => h.startsWith('0x') ? h.slice(2) : h;
  const pad32 = (h) => strip(h).padStart(64, '0');
  const encUint = (v) => pad32(BigInt(v).toString(16));
  const encAddr = (a) => pad32(strip(a).toLowerCase());
  function utf8hex(s) {
    return [...new TextEncoder().encode(s)].map(b => b.toString(16).padStart(2, '0')).join('');
  }
  /// encode args given type list; supports uint*, address, string
  function encodeArgs(types, args) {
    const head = [], tail = [];
    let tailBase = types.length * 32;
    for (let i = 0; i < types.length; i++) {
      const t = types[i], v = args[i];
      if (t === 'string' || t === 'bytes') {
        const hx = t === 'string' ? utf8hex(v) : strip(v);
        head.push(encUint(tailBase + tail.join('').length / 2));
        const padded = hx.padEnd(Math.ceil(hx.length / 64) * 64, '0');
        tail.push(encUint(hx.length / 2) + padded);
      } else if (t === 'address') head.push(encAddr(v));
      else if (t === 'bytes32') head.push(strip(v).padEnd(64, '0'));
      else head.push(encUint(v));
    }
    return head.join('') + tail.join('');
  }

  // ---------------------------------------------------------------- decoding
  /// cursor decoder; types: uint, bool, address, string, bytes,
  /// uintN[k] (static array), uint16[] / uint32[] (dynamic array)
  function decodeReturn(types, dataHex) {
    const d = strip(dataHex);
    const word = (i) => d.slice(i * 64, i * 64 + 64);
    const u = (i) => BigInt('0x' + (word(i) || '0'));
    const out = [];
    let slot = 0;
    for (const t of types) {
      const mStatic = t.match(/^(uint\d*|bool|address)\[(\d+)\]$/);
      const mDyn = t.match(/^(uint\d*)\[\]$/);
      const isAddrArr = t === 'address[]';
      if (mStatic) {
        const n = +mStatic[2];
        const arr = [];
        for (let k = 0; k < n; k++) arr.push(Number(u(slot + k)));
        out.push(arr); slot += n;
      } else if (mDyn || isAddrArr) {
        const off = Number(u(slot)) / 32;
        const len = Number(u(off));
        const arr = [];
        // address[]: each element is a 32-byte word; take its last 40 hex chars.
        for (let k = 0; k < len; k++)
          arr.push(isAddrArr ? '0x' + word(off + 1 + k).slice(24) : Number(u(off + 1 + k)));
        out.push(arr); slot++;
      } else if (t === 'string' || t === 'bytes') {
        const off = Number(u(slot)) / 32;
        const len = Number(u(off));
        const hx = d.slice((off + 1) * 64, (off + 1) * 64 + len * 2);
        if (t === 'bytes') {
          const bytes = new Uint8Array(len);
          for (let k = 0; k < len; k++) bytes[k] = parseInt(hx.slice(k * 2, k * 2 + 2), 16);
          out.push(bytes);
        } else {
          const bytes = new Uint8Array(len);
          for (let k = 0; k < len; k++) bytes[k] = parseInt(hx.slice(k * 2, k * 2 + 2), 16);
          out.push(new TextDecoder().decode(bytes));
        }
        slot++;
      } else if (t === 'bool') { out.push(u(slot) !== 0n); slot++; }
      else if (t === 'address') { out.push('0x' + word(slot).slice(24)); slot++; }
      else if (t === 'uint256big') { out.push(u(slot)); slot++; }
      else { out.push(Number(u(slot))); slot++; }
    }
    return out;
  }

  // ---------------------------------------------------------------- calls
  async function call(to, selector, types = [], args = [], retTypes = []) {
    const data = '0x' + selector + encodeArgs(types, args);
    const res = await rpc('eth_call', [{ to, data }, 'latest']);
    return retTypes.length ? decodeReturn(retTypes, res) : res;
  }
  async function send(to, selector, types = [], args = [], gas = 300000000) {
    const data = '0x' + selector + encodeArgs(types, args);
    const txh = await rpc('eth_sendTransaction', [{ from: FROM, to, data, gas: '0x' + gas.toString(16) }]);
    // anvil automines; poll briefly for the receipt
    for (let i = 0; i < 100; i++) {
      const rec = await rpc('eth_getTransactionReceipt', [txh]);
      if (rec) {
        if (rec.status !== '0x1') throw new Error('tx reverted');
        return rec;
      }
      await new Promise(r => setTimeout(r, 60));
    }
    throw new Error('tx timeout');
  }

  async function init() {
    const dep = await (await fetch('deployment.json')).json();
    ADDR = dep;
    if (dep.rpc) URL = dep.rpc;
    const accounts = await rpc('eth_accounts', []);
    FROM = accounts[0];
    return { addr: ADDR, from: FROM };
  }

  // Exposed so the UI can decode a struct return (returns (Struct memory)) that
  // carries a leading tuple-offset word the flat `call` decoder can't unwrap on
  // its own — the caller strips the offset word, then hands the inner data here.
  return { init, rpc, call, send, decode: decodeReturn, get from() { return FROM; }, get addr() { return ADDR; } };
})();
