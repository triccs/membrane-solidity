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

  // ------------------------------------------------ general ABI codec (2026-09-28)
  // Full Solidity ABI encoding for the campaign / community / IG / bracket
  // surfaces, whose calls take and return STRUCTS (ModeSpec, DailiesTerms,
  // GhostSpec, Terms, RaceCfg, Content) and dynamic arrays of structs. Type
  // strings: uintN / intN / bool / address / bytesN / bytes / string, `T[]`,
  // `T[k]`, and `tuple(T1,T2,...)` (or bare `(T1,...)`). Decoding: uint/int of
  // <= 48 bits -> Number, wider -> BigInt; tuples -> arrays (positional), bytes
  // -> Uint8Array. The legacy flat encoder/decoder above stays the path for
  // every pre-existing selector (byte-identical); `call`/`send` switch to this
  // codec only when a type needs it (a tuple, a signed int, an array of
  // non-uints or of arrays).
  const ABI = (() => {
    function split(inner) {
      const out = []; let depth = 0, cur = '';
      for (const ch of inner) {
        if (ch === '(') depth++;
        if (ch === ')') depth--;
        if (ch === ',' && depth === 0) { out.push(cur.trim()); cur = ''; } else cur += ch;
      }
      if (cur.trim()) out.push(cur.trim());
      return out;
    }
    function parse(t) {
      t = t.trim();
      const arr = t.match(/^(.*)\[(\d*)\]$/);
      if (arr) return { k: 'array', of: parse(arr[1]), len: arr[2] === '' ? null : +arr[2] };
      if (t.startsWith('tuple(')) t = t.slice(5);
      if (t.startsWith('(')) return { k: 'tuple', comps: split(t.slice(1, -1)).map(parse) };
      if (t === 'uint256big') return { k: 'uint', bits: 256, big: true };
      let m = t.match(/^uint(\d*)$/); if (m) return { k: 'uint', bits: +(m[1] || 256) };
      m = t.match(/^int(\d*)$/); if (m) return { k: 'int', bits: +(m[1] || 256) };
      if (t === 'bool' || t === 'address' || t === 'string' || t === 'bytes') return { k: t };
      m = t.match(/^bytes(\d+)$/); if (m) return { k: 'bytesN', n: +m[1] };
      throw new Error('abi: bad type ' + t);
    }
    const dyn = (n) => n.k === 'bytes' || n.k === 'string' || (n.k === 'array' && (n.len === null || dyn(n.of)))
      || (n.k === 'tuple' && n.comps.some(dyn));
    const headWords = (n) => dyn(n) ? 1 : n.k === 'array' ? n.len * headWords(n.of)
      : n.k === 'tuple' ? n.comps.reduce((s, c) => s + headWords(c), 0) : 1;
    const w = (v) => BigInt.asUintN(256, BigInt(v)).toString(16).padStart(64, '0');
    function bytesHex(v) {
      if (v instanceof Uint8Array || Array.isArray(v)) return [...v].map(b => (b & 255).toString(16).padStart(2, '0')).join('');
      return String(v).replace(/^0x/, '');
    }
    function encList(nodes, vals) {
      let head = '', tail = '';
      const hw = nodes.reduce((s, n) => s + headWords(n), 0) * 32;
      nodes.forEach((n, i) => {
        const e = enc(n, vals[i]);
        if (dyn(n)) { head += w(hw + tail.length / 2); tail += e; } else head += e;
      });
      return head + tail;
    }
    function enc(n, v) {
      switch (n.k) {
        case 'uint': case 'int': return w(typeof v === 'boolean' ? (v ? 1 : 0) : v);
        case 'bool': return w(v ? 1 : 0);
        case 'address': return String(v).replace(/^0x/, '').toLowerCase().padStart(64, '0');
        case 'bytesN': return bytesHex(v).padEnd(64, '0');
        case 'string': case 'bytes': {
          const hx = n.k === 'string' ? utf8hex(v) : bytesHex(v);
          return w(hx.length / 2) + hx.padEnd(Math.ceil(hx.length / 64) * 64, '0');
        }
        case 'array': {
          const items = Array.from(v || []);
          const body = encList(items.map(() => n.of), items);
          return n.len === null ? w(items.length) + body : body;
        }
        case 'tuple': return encList(n.comps, v);
      }
    }
    function dec(n, d, base, at) {
      // base: word index the enclosing head is relative to; at: this slot's word
      const word = (i) => d.slice(i * 64, i * 64 + 64) || '0'.repeat(64);
      if (dyn(n) && at !== null) {
        const off = Number(BigInt('0x' + word(at))) / 32;
        return dec(n, d, base + off, null, true);
      }
      const p = at === null ? base : at;
      switch (n.k) {
        case 'uint': { const x = BigInt('0x' + word(p)); return n.big || n.bits > 48 ? x : Number(x); }
        case 'int': { const x = BigInt.asIntN(n.bits, BigInt('0x' + word(p))); return n.bits > 48 ? x : Number(x); }
        case 'bool': return BigInt('0x' + word(p)) !== 0n;
        case 'address': return '0x' + word(p).slice(24);
        case 'bytesN': return '0x' + word(p).slice(0, n.n * 2);
        case 'string': case 'bytes': {
          const len = Number(BigInt('0x' + word(p)));
          const hx = d.slice((p + 1) * 64, (p + 1) * 64 + len * 2);
          const b = new Uint8Array(len);
          for (let k = 0; k < len; k++) b[k] = parseInt(hx.slice(k * 2, k * 2 + 2), 16);
          return n.k === 'bytes' ? b : new TextDecoder().decode(b);
        }
        case 'array': {
          let len = n.len, start = p;
          if (len === null) { len = Number(BigInt('0x' + word(p))); start = p + 1; }
          return decList(Array(len).fill(n.of), d, start);
        }
        case 'tuple': return decList(n.comps, d, p);
      }
    }
    function decList(nodes, d, start) {
      const out = []; let slot = start;
      for (const n of nodes) {
        out.push(dyn(n) ? dec(n, d, start, slot) : dec(n, d, slot, null));
        slot += dyn(n) ? 1 : headWords(n);
      }
      return out;
    }
    return {
      encode: (types, vals) => encList(types.map(parse), vals),
      decode: (types, hex) => decList(types.map(parse), strip(hex), 0),
      parse,
    };
  })();
  /// A type the legacy flat codec cannot express (or would mis-decode).
  const needsAbi = (t) => /\(|^int|\]\[|^(bool|address|string|bytes\d*|int\d*)\[|^\(|tuple/.test(t);

  // ---------------------------------------------------------------- calls
  const legacyArg = (t) => /^(uint\d*|bool|address|string|bytes|bytes32)$/.test(t);
  function encodeCall(types, args) {
    return types.every(legacyArg) ? encodeArgs(types, args) : ABI.encode(types, args);
  }
  function decodeCall(retTypes, res) {
    return retTypes.some(needsAbi) ? ABI.decode(retTypes, res) : decodeReturn(retTypes, res);
  }
  async function call(to, selector, types = [], args = [], retTypes = []) {
    const data = '0x' + selector + encodeCall(types, args);
    const res = await rpc('eth_call', [{ to, data, from: FROM }, 'latest']);
    return retTypes.length ? decodeCall(retTypes, res) : res;
  }
  /// Pull the revert selector (custom error) out of an eth_call failure so the
  /// UI can name it (the receipt of a reverted tx carries no reason).
  async function revertData(to, data) {
    try { await rpc('eth_call', [{ from: FROM, to, data }, 'latest']); return null; }
    catch (e) {
      const m = String(e.message).match(/0x[0-9a-fA-F]{8,}/);
      return m ? m[0] : String(e.message);
    }
  }
  async function send(to, selector, types = [], args = [], gas = 300000000) {
    const data = '0x' + selector + encodeCall(types, args);
    const txh = await rpc('eth_sendTransaction', [{ from: FROM, to, data, gas: '0x' + gas.toString(16) }]);
    // anvil automines; poll briefly for the receipt
    for (let i = 0; i < 100; i++) {
      const rec = await rpc('eth_getTransactionReceipt', [txh]);
      if (rec) {
        if (rec.status !== '0x1') {
          const why = await revertData(to, data);
          const err = new Error('tx reverted' + (why ? ' ' + why : ''));
          err.revert = why;
          throw err;
        }
        return rec;
      }
      await new Promise(r => setTimeout(r, 60));
    }
    throw new Error('tx timeout');
  }
  /// Send FROM another unlocked anvil account (dev helpers: bracket fill-ins).
  async function sendFrom(from, to, selector, types = [], args = [], gas = 300000000) {
    const saved = FROM; FROM = from;
    try { return await send(to, selector, types, args, gas); } finally { FROM = saved; }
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
  return { init, rpc, call, send, sendFrom, abi: ABI, decode: decodeReturn, get from() { return FROM; }, get addr() { return ADDR; } };
})();
