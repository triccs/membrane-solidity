// observe.ts — read-only observation library. No mutations.

import { spawnSync } from "node:child_process";
import {
  getRpc, getWorld, addr, callRead, callReadAt, getIndex, resolveName,
  selectorName, getLastTxHash,
} from "./world.ts";
import {
  bytes32ToStr, strToBytes32, keccak256, hexToBytes, bytesToHex, decodeLog,
  encodeParams, decodeParams, selectorFromSig, decodeRevert, type AbiParam,
} from "./abi.ts";

// _timers lives at storage slot 24 (forge inspect LiquidationEngine
// storage-layout). value slot = keccak256(abi.encode(key, 24)) where
// key = keccak256(abi.encode(owner, positionId)). The LiquidationTimer struct
// {bool active; uint64 startTime; address caller} packs into one word:
//   byte  0     = active, bytes 1..8 = startTime (uint64), bytes 9..28 = caller
const TIMERS_SLOT = 24n;

function abiEncode2(a: Uint8Array, b: Uint8Array): Uint8Array {
  const out = new Uint8Array(64);
  out.set(a, 0);
  out.set(b, 32);
  return out;
}
function word(x: bigint): Uint8Array {
  const out = new Uint8Array(32);
  for (let i = 31; i >= 0; i--) { out[i] = Number(x & 0xffn); x >>= 8n; }
  return out;
}
function addrWord(a: string): Uint8Array {
  const out = new Uint8Array(32);
  out.set(hexToBytes(a).slice(-20), 12);
  return out;
}

function timerKey(owner: string, pid: bigint): Uint8Array {
  return keccak256(abiEncode2(addrWord(owner), word(pid)));
}
function timerSlot(owner: string, pid: bigint): string {
  const key = timerKey(owner, pid);
  return bytesToHex(keccak256(abiEncode2(key, word(TIMERS_SLOT))));
}

export async function getTimer(
  positionId: string,
  owner: string,
): Promise<{ active: boolean; startTime: string; expiresAt: string } | null> {
  const pid = BigInt(positionId);
  const [active] = await callRead("LiquidationEngine", "isTimerActive", [pid, owner]);
  const slot = timerSlot(owner.toLowerCase(), pid);
  const raw = await getRpc().raw("eth_getStorageAt", [addr("liquidationEngine"), slot, "latest"]);
  const v = BigInt(raw);
  const activeBit = (v & 0xffn) !== 0n;
  const startTime = (v >> 8n) & 0xffffffffffffffffn;
  if (!active && !activeBit && startTime === 0n) return null;
  const [delay] = await callRead("LiquidationEngine", "liquidationDelay", []);
  return {
    active: Boolean(active),
    startTime: startTime.toString(),
    expiresAt: (startTime + BigInt(delay)).toString(),
  };
}

export type Collateral = { denom: string; amount: string; price: string; ratio: string };

// currentLtv formula (Cdp.sol:3754-3769):
//   collateralValue cv = Σ floor(prices[i]*amounts[i]/1e18)   [prices: 1e18=$1]
//   debtValue          = floor(creditPrice*totalDebt/1e18)
//   currentLtv         = cv==0 ? (debt>0? MAX:0) : floor(debtValue*1e18/cv)
//                        (1e18 = 100%).  positionCollateral returns this value
//   directly as its 8th field — we surface it and re-derive it for the diff.
export async function positionState(args: { positionId: string; owner: string }): Promise<{
  debt: string;
  creditPrice: string;
  collateral: Collateral[];
  avgMaxLtv: string;
  avgMaxBorrowLtv: string;
  avgMaxThresholdToDelay: string;
  immediateThreshold: string;
  currentLtv: string;
  timer: { active: boolean; startTime: string; expiresAt: string } | null;
  healthy: boolean;
}> {
  const pid = BigInt(args.positionId);
  const [totalDebt, creditPrice] = await callRead("Cdp", "positionDebt", [pid, args.owner], 2);
  const pc = await callRead("Cdp", "positionCollateral", [pid, args.owner]);
  const assets = pc[0] as string[];
  const amounts = pc[1] as bigint[];
  const ratios = pc[2] as bigint[];
  const prices = pc[3] as bigint[];
  const avgMaxLtv = pc[4] as bigint;
  const avgMaxBorrowLtv = pc[5] as bigint;
  const avgMaxThresholdToDelay = pc[6] as bigint;
  const currentLtv = pc[7] as bigint;
  // Immediate-liquidation threshold (LiquidationEngine.sol:1859). NOTE: the
  // deployed Cdp hardcodes each position's max_threshold_to_delay to 0
  // (Cdp.sol:1245) and never syncs the genesis value, so this equals avgMaxLtv
  // and the delay-timer band is empty as deployed.
  const immediateThreshold = avgMaxLtv + (avgMaxThresholdToDelay * avgMaxLtv) / (10n ** 18n);
  const collateral: Collateral[] = assets.map((d, i) => ({
    denom: bytes32ToStr(d),
    amount: amounts[i].toString(),
    price: prices[i].toString(),
    ratio: ratios[i].toString(),
  }));
  const timer = await getTimer(args.positionId, args.owner);
  return {
    debt: BigInt(totalDebt).toString(),
    creditPrice: BigInt(creditPrice).toString(),
    collateral,
    avgMaxLtv: avgMaxLtv.toString(),
    avgMaxBorrowLtv: avgMaxBorrowLtv.toString(),
    avgMaxThresholdToDelay: avgMaxThresholdToDelay.toString(),
    immediateThreshold: immediateThreshold.toString(),
    currentLtv: currentLtv.toString(),
    timer,
    healthy: currentLtv <= avgMaxLtv,
  };
}

// ------------------------------------------------------------ light reads (diff)
export async function oraclePrice(denom: string): Promise<string> {
  const [price] = await callRead("Oracle", "getPrice", [denomBytes(denom)]);
  return BigInt(price).toString();
}
export async function tokenBalance(tokenAddr: string, account: string): Promise<string> {
  const { callReadAt } = await import("./world.ts");
  const [bal] = await callReadAt("MembraneToken", tokenAddr, "balanceOf", [account]);
  return BigInt(bal).toString();
}
export function denomBytes(denom: string): string {
  return denom.startsWith("0x") ? denom : strToBytes32(denom);
}

// position core used for stateDiff (debt+collateral totals+ltv), tolerant of a
// non-existent position (returns zeros).
export async function positionCore(positionId: string, owner: string): Promise<{ debt: string; collateralTotal: string; currentLtv: string }> {
  try {
    const s = await positionState({ positionId, owner });
    const collTotal = s.collateral.reduce((a, c) => a + BigInt(c.amount), 0n);
    return { debt: s.debt, collateralTotal: collTotal.toString(), currentLtv: s.currentLtv };
  } catch {
    return { debt: "0", collateralTotal: "0", currentLtv: "0" };
  }
}

// ------------------------------------------------------------ readStorage
const REPO_ROOT = new URL("../../../", import.meta.url).pathname.replace(/\/$/, "");
const layoutCache = new Map<string, Map<string, string>>();
function loadLayout(contract: string): Map<string, string> {
  if (layoutCache.has(contract)) return layoutCache.get(contract)!;
  const m = new Map<string, string>();
  const res = spawnSync("forge", ["inspect", contract, "storageLayout", "--json"], {
    cwd: REPO_ROOT, encoding: "utf8", maxBuffer: 32 * 1024 * 1024,
  });
  try {
    const j = JSON.parse(res.stdout);
    for (const v of j.storage ?? []) m.set(v.label, String(v.slot));
  } catch {
    /* leave empty */
  }
  layoutCache.set(contract, m);
  return m;
}

export async function readStorage(args: { contract: string; slotOrVar: string }): Promise<{ value: string; slot: string }> {
  const address = isAddress(args.contract) ? args.contract : addr(mapName(args.contract));
  let slot: string;
  const s = args.slotOrVar;
  if (/^0x[0-9a-fA-F]+$/.test(s) || /^\d+$/.test(s)) {
    slot = /^0x/.test(s) ? s : "0x" + BigInt(s).toString(16);
  } else {
    // named var → forge inspect layout (best effort; needs the Solidity
    // contract NAME, e.g. "LiquidationEngine" — not the address-key/address).
    const cn = isAddress(args.contract) ? "" : args.contract;
    const layout = cn ? loadLayout(cn) : new Map();
    const found = layout.get(s);
    if (!found) throw new Error(`cannot resolve storage var "${s}" (pass a numeric slot, or a known contract name)`);
    slot = "0x" + BigInt(found).toString(16);
  }
  const value = await getRpc().raw("eth_getStorageAt", [address, slot, "latest"]);
  return { value, slot };
}
function isAddress(s: string): boolean {
  return /^0x[0-9a-fA-F]{40}$/.test(s);
}
function mapName(name: string): string {
  const m: Record<string, string> = {
    Cdp: "cdp", Oracle: "oracle", LiquidationEngine: "liquidationEngine",
    Debt: "debt", Collateral: "collateral", WETH: "wethToken", CDT: "cdtToken",
    MockV3Pool: "mockPool",
  };
  return m[name] ?? name;
}

// ------------------------------------------------------------ lastEvents
export type EventOut = { name: string; contract: string; args: Record<string, string> };
export async function lastEvents(args: { n?: number; contract?: string }): Promise<EventOut[]> {
  const n = args.n ?? 20;
  const latest = Number(await getRpc().raw("eth_blockNumber", []));
  const from = "0x" + Math.max(0, latest - 500).toString(16);
  const filter: any = { fromBlock: from, toBlock: "latest" };
  if (args.contract) {
    const a = isAddress(args.contract) ? args.contract : addr(mapName(args.contract));
    filter.address = a;
  }
  const logs = (await getRpc().raw("eth_getLogs", [filter])) as any[];
  const { events } = getIndex();
  const out: EventOut[] = [];
  for (const log of logs) {
    const d = decodeLog(log, events);
    if (d) out.push({ name: d.name, contract: resolveName(log.address), args: d.args });
  }
  return out.slice(-n);
}

// ------------------------------------------------------------ traceLastTx
export async function traceLastTx(): Promise<{ tree: string }> {
  const hash = getLastTxHash();
  if (!hash) return { tree: "(no tx yet)" };
  const trace = await getRpc().traceCall(hash);
  const lines: string[] = [];
  render(trace, 0, lines);
  return { tree: lines.join("\n") };
}
function render(frame: any, depth: number, out: string[]): void {
  const indent = "  ".repeat(depth);
  const to = (frame.to ?? "").toLowerCase();
  const cn = resolveName(to);
  const input: string = frame.input ?? "0x";
  const sel = input.length >= 10 ? input.slice(0, 10) : "";
  let fn = sel ? selectorName(sel, to) : "(fallback)";
  // keep only the member name for readability, retaining contract via cn
  const short = fn.includes(".") ? fn.split(".").slice(-1)[0] : fn;
  const label = cn && !fn.startsWith(cn + ".") ? `${cn}.${short}` : fn;
  const gas = frame.gasUsed ? ` gas=${parseInt(frame.gasUsed, 16)}` : "";
  const typ = frame.type && frame.type !== "CALL" ? ` [${frame.type}]` : "";
  const rev = frame.error ? `  !! ${frame.error}${frame.revertReason ? " " + frame.revertReason : ""}` : "";
  out.push(`${indent}${label}${typ}${gas}${rev}`);
  for (const c of frame.calls ?? []) render(c, depth + 1, out);
}

// =========================================================================
// Adversarial view observations (read-only). Same rpc/abi helper style as the
// diff reads above — no cast, no ethers/viem: callRead / callReadAt for typed
// getters, getRpc().call for the generic staticcall escape hatch, and the
// abi.ts codec for encode/decode. Every one is a pure view; a revert is itself
// an observation and is returned as data, never thrown.
// =========================================================================

// ------------------------------------------------------------ token resolution
// token = "CDT" | "MBRN" | "WETH" | raw 0x-address. Resolves to the world.json
// deployment address. MBRN is not deployed in the sandbox world → a clear throw
// rather than a silent zero.
function resolveTokenAddr(token: string): string {
  if (isAddress(token)) return token;
  const key: Record<string, string> = {
    CDT: "cdtToken", MBRN: "mbrnToken", WETH: "wethToken",
  };
  const w = getWorld();
  const k = key[token] ?? token;
  const a = w.addresses[k];
  if (!a) throw new Error(`no token address for "${token}" in world.json`);
  return a;
}

// contract = world.json role-key ("cdp"), Solidity name ("Cdp"/"WETH"/"CDT"),
// or a raw 0x-address.
function resolveContractAddr(name: string): string {
  if (isAddress(name)) return name;
  const w = getWorld();
  if (w.addresses[name]) return w.addresses[name];
  return addr(mapName(name));
}

// ------------------------------------------------------------ debtBasket
// Debt.basket is a public state var (Debt.sol:53) → the auto-getter returns the
// full Basket struct (Debt.sol:30-45) as a flat tuple. cdt_minted tracks
// PRINCIPAL only; accrued interest lives in pending_revenue and is never minted
// (see ADVERSARIAL-AUTHORING false-positive trap #1).
export async function debtBasket(): Promise<{
  cdt_minted: string;
  pending_revenue: string;
  debt_cap: string;
  base_interest_rate: string;
  last_accrued: string;
  circuit_breaker: boolean;
  distribute_revenue: boolean;
}> {
  const r = await callRead("Debt", "basket", []);
  return {
    cdt_minted: BigInt(r[0]).toString(),
    pending_revenue: BigInt(r[1]).toString(),
    debt_cap: BigInt(r[2]).toString(),
    base_interest_rate: BigInt(r[3]).toString(),
    last_accrued: BigInt(r[4]).toString(),
    circuit_breaker: Boolean(r[5]),
    distribute_revenue: Boolean(r[6]),
  };
}

// ------------------------------------------------------------ token supply/bal
export async function tokenTotalSupply(args: { token: string }): Promise<{ value: string }> {
  const [v] = await callReadAt("MembraneToken", resolveTokenAddr(args.token), "totalSupply", []);
  return { value: BigInt(v).toString() };
}

export async function tokenBalanceOf(args: { token: string; account: string }): Promise<{ value: string }> {
  const [v] = await callReadAt("MembraneToken", resolveTokenAddr(args.token), "balanceOf", [args.account]);
  return { value: BigInt(v).toString() };
}

// ------------------------------------------------------------ oracle reads
// getPrice(bytes32) → (price, timestamp) (Oracle.sol). denom mapped to bytes32
// exactly as actions.ts/setPrice does it (denomBytes, above).
export async function oracleGetPrice(args: { denom: string }): Promise<{ price: string; updatedAt: string }> {
  const [price, updatedAt] = await callRead("Oracle", "getPrice", [denomBytes(args.denom)]);
  return { price: BigInt(price).toString(), updatedAt: BigInt(updatedAt).toString() };
}

// isPriceSafe(bytes32) → bool. A revert is an observation: return safe:false
// with reverted:true rather than throwing (an unpriced/stale denom is exactly
// what an adversarial predicate wants to see).
export async function oracleIsPriceSafe(args: { denom: string }): Promise<{ safe: boolean; reverted?: boolean }> {
  try {
    const [safe] = await callRead("Oracle", "isPriceSafe", [denomBytes(args.denom)]);
    return { safe: Boolean(safe) };
  } catch {
    return { safe: false, reverted: true };
  }
}

// ------------------------------------------------------------ viewCall (generic)
// Generic staticcall escape hatch. contract = world.json key/name/address;
// fn = a Solidity signature ("getPrice(bytes32)", "totalSupply()"); args =
// string[] coerced per the signature's declared input types. The return type is
// NOT part of the signature: a one-word return is decoded as a single uint256
// value (raw hex always provided so a caller can reinterpret an address/bool);
// a multi-word return is handed back as raw hex. Any revert → {value:null,
// reverted:true, revert:<decoded or raw>}. Limitation: input parsing is a flat
// comma split — nested tuple/array-of-tuple inputs are out of scope (use a named
// observation for those).
export async function viewCall(args: { contract: string; fn: string; args?: string[] }): Promise<{ value: string | null; raw?: string; reverted?: boolean; revert?: string }> {
  const sig = args.fn.trim();
  const m = sig.match(/^([A-Za-z_]\w*)\s*\((.*)\)$/);
  if (!m) throw new Error(`viewCall: not a Solidity signature: "${args.fn}"`);
  const types = m[2].trim() === "" ? [] : m[2].split(",").map((t) => t.trim());
  const params: AbiParam[] = types.map((t) => ({ type: t }));
  const rawArgs = args.args ?? [];
  if (rawArgs.length !== params.length)
    throw new Error(`viewCall: ${params.length} arg(s) expected for "${sig}", got ${rawArgs.length}`);
  const values = params.map((p, i) => coerceArg(p.type, rawArgs[i]));
  const selector = selectorFromSig(sig);
  const data = selector + bytesToHex(encodeParams(params, values)).slice(2);
  const to = resolveContractAddr(args.contract);
  try {
    const ret = await getRpc().call({ to, data });
    const bytes = hexToBytes(ret);
    if (bytes.length === 0) return { value: null, raw: ret };
    if (bytes.length === 32) {
      const [v] = decodeParams([{ type: "uint256" }], bytes);
      return { value: (v as bigint).toString(), raw: ret };
    }
    return { value: ret, raw: ret };
  } catch (e) {
    const rev = decodeRevert((e as any).rpcData, getIndex().errors)
      ?? (e as any).rpcMessage ?? (e as Error).message;
    return { value: null, reverted: true, revert: String(rev) };
  }
}

// coerce a string arg to the JS value abi.ts's encoder expects for `type`.
function coerceArg(type: string, raw: string): any {
  if (type === "bool") return raw === "true" || raw === "1";
  if (type === "address") return raw;
  if (type === "bytes32") return raw.startsWith("0x") ? raw : strToBytes32(raw);
  if (/^bytes\d*$/.test(type)) return raw;
  if (/^u?int\d*$/.test(type)) return coerceUint(raw);
  if (type === "string") return raw;
  // arrays / tuples not supported by the flat parser
  throw new Error(`viewCall: unsupported arg type "${type}"`);
}
function coerceUint(raw: string): bigint {
  const s = raw.trim();
  if (/^0x[0-9a-fA-F]+$/.test(s)) return BigInt(s);
  if (/^\d+$/.test(s)) return BigInt(s);
  const ne = s.match(/^(\d+)(?:\.(\d+))?e(\d+)$/i);
  if (ne) {
    const intPart = ne[1];
    const fracPart = ne[2] ?? "";
    const exp = parseInt(ne[3], 10);
    if (fracPart.length > exp) throw new Error(`viewCall: too many decimals in "${raw}"`);
    return BigInt(intPart + fracPart) * 10n ** BigInt(exp - fracPart.length);
  }
  throw new Error(`viewCall: cannot parse uint arg "${raw}"`);
}
