// world.ts — the game world. Boots anvil, runs DeployFullSystem, wires the
// oracle + WETH mint role + a MockV3Pool, seeds a price, control-probes, and
// persists everything to world.json. Also holds the shared context (rpc,
// addresses, event/error index, generic contract call helpers) that
// actions.ts / observe.ts build on.

import { spawn, spawnSync } from "node:child_process";
import { readFileSync, writeFileSync, existsSync } from "node:fs";
import { DatabaseSync } from "node:sqlite";
import { makeRpc, type Rpc, type Receipt, type Log } from "./rpc.ts";
import {
  loadArtifact, findFunction, encodeCall, decodeReturn, hexToBytes, bytesToHex,
  strToBytes32, buildEventIndex, decodeLog, decodeRevert, keccak256,
  type Fragment, type EventDef, type ErrorDef,
} from "./abi.ts";

// ----------------------------------------------------------------- constants
const REPO_ROOT = new URL("../../../", import.meta.url).pathname.replace(/\/$/, "");
const SANDBOX_DIR = new URL("./", import.meta.url).pathname.replace(/\/$/, "");
const WORLD_JSON = `${SANDBOX_DIR}/world.json`;
const GRAPH_DB = `${SANDBOX_DIR}/../graph.db`;
export const PORT = 8546;
export const RPC_URL = `http://127.0.0.1:${PORT}`;
export const WETH = strToBytes32("WETH");
export const SEED_PRICE = 2000000000000000000000n; // 2000e18

// Deterministic anvil dev accounts (#0 broadcaster/owner, #1 governance).
export const OWNER = {
  address: "0xf39fd6e51aad88f6f4ce6ab8827279cfffb92266",
  key: "0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80",
};
export const GOV = {
  address: "0x70997970c51812dc3a010c7d01b50e0d17dc79c8",
  key: "0x59c6995e998f97a5a0044966f0945389dc9e86dae88c7a8412f4603b6b78690d",
};
// anvil #2 — a standing LiqQueue bidder seeded at setup so liquidations have an
// on-chain counterparty (bare anvil has no external market / working sell-wall).
export const BIDDER = {
  address: "0x3c44cdddb6a900fa2b585dd299e03d12fa4293bc",
  key: "0x5de4111afa1a4b94908f83103eb1f1706367c2e68ca870fc3fb9a804cdab365a",
};

// Contracts whose ABIs feed the event/error decoder.
const INDEX_CONTRACTS = [
  "Cdp", "LiquidationEngine", "Oracle", "Debt", "Collateral", "MembraneToken",
  "LiqQueue", "Auction", "RevenueDistributor", "LtvDisco", "Transmuter",
  "CapController", "MockV3Pool", "LiquidationEscrow",
];

// ----------------------------------------------------------------- types
export type World = {
  port: number;
  pid: number | null;
  rpcUrl: string;
  chainId: number;
  addresses: Record<string, string>;
  accounts: { owner: { address: string; key: string }; gov: { address: string; key: string } };
  seededPrice: string;
};

export type EventOut = { name: string; contract: string; args: Record<string, string> };

// ----------------------------------------------------------------- state
let W: World | null = null;
let rpc: Rpc = makeRpc(RPC_URL);
let EVENTS: Map<string, EventDef> = new Map();
let ERRORS: Map<string, ErrorDef> = new Map();
let ADDR2NAME: Map<string, string> = new Map();
let SELECTORS: Map<string, { qualified: string; contract: string }[]> = new Map();
let senderOverride: string | null = null;
let lastTxHash: string | null = null;

// ----------------------------------------------------------------- accessors
export function getWorld(): World {
  if (!W) throw new Error("world not initialized");
  return W;
}
export function getRpc(): Rpc {
  return rpc;
}
export function getIndex() {
  return { events: EVENTS, errors: ERRORS };
}
// Map ABI/contract names to world.addresses role keys.
const NAME_TO_KEY: Record<string, string> = {
  Oracle: "oracle", Cdp: "cdp", LiquidationEngine: "liquidationEngine",
  Debt: "debt", Collateral: "collateral", MockV3Pool: "mockPool",
  LiqQueue: "liqQueue", LiquidationEscrow: "liqEscrow",
  UniswapV3SellWallRouter: "sellWall",
};
export const CDT = strToBytes32("CDT");
export function addr(name: string): string {
  const key = getWorld().addresses[name] ? name : (NAME_TO_KEY[name] ?? name);
  const a = getWorld().addresses[key];
  if (!a) throw new Error(`unknown contract in world: ${name}`);
  return a;
}
export function setSenderOverride(a: string | null): void {
  senderOverride = a ? a.toLowerCase() : null;
}
export function getLastTxHash(): string | null {
  return lastTxHash;
}
export function resolveName(address: string): string {
  return ADDR2NAME.get((address ?? "").toLowerCase()) ?? address;
}

// ----------------------------------------------------------------- safety
export async function assertChain(): Promise<number> {
  const id = await rpc.chainId();
  if (id !== 31337) throw new Error(`refusing: chainId ${id} != 31337 (not the local sandbox)`);
  return id;
}

// ----------------------------------------------------------------- keys
const KEYS: Record<string, string> = {
  [OWNER.address.toLowerCase()]: OWNER.key,
  [GOV.address.toLowerCase()]: GOV.key,
};

// ----------------------------------------------------------------- low-level calls
function fragOf(contract: string, fn: string, argCount?: number): Fragment {
  return findFunction(loadArtifact(contract).abi, fn, argCount);
}

// Read-only eth_call. Returns decoded outputs array.
export async function callRead(contract: string, fn: string, args: any[], argCount?: number): Promise<any[]> {
  const f = fragOf(contract, fn, argCount ?? args.length);
  const data = encodeCall(f, args);
  const ret = await rpc.call({ to: addr(contract), data });
  return decodeReturn(f, ret);
}
// callRead against an explicit address (for tokens/pools not in world.addresses).
export async function callReadAt(contract: string, address: string, fn: string, args: any[], argCount?: number): Promise<any[]> {
  const f = fragOf(contract, fn, argCount ?? args.length);
  const data = encodeCall(f, args);
  const ret = await rpc.call({ to: address, data });
  return decodeReturn(f, ret);
}

export type WriteResult = {
  ok: boolean;
  txHash: string | null;
  revert: string | null;
  events: EventOut[];
  gasUsed: string;
  receipt: Receipt | null;
};

// Send a contract write from an unlocked account, decode events + revert.
export async function sendWrite(
  contract: string,
  fn: string,
  args: any[],
  opts?: { sender?: string; argCount?: number; addressOverride?: string },
): Promise<WriteResult> {
  const to = opts?.addressOverride ?? addr(contract);
  const f = fragOf(contract, fn, opts?.argCount ?? args.length);
  const data = encodeCall(f, args);
  const from = (opts?.sender ?? senderOverride ?? OWNER.address).toLowerCase();
  await ensureUnlocked(from);
  try {
    const { hash, receipt } = await rpc.sendTx({ from, to, data });
    lastTxHash = hash;
    if (receipt.status === "0x1") {
      return { ok: true, txHash: hash, revert: null, events: decodeReceiptEvents(receipt), gasUsed: BigInt(receipt.gasUsed).toString(), receipt };
    }
    // reverted on-chain: re-run as eth_call to surface the revert data
    const rev = await callRevert(to, data, from);
    return { ok: false, txHash: hash, revert: rev, events: decodeReceiptEvents(receipt), gasUsed: BigInt(receipt.gasUsed).toString(), receipt };
  } catch (e) {
    // submission-time revert (anvil rejected before mining)
    const rev = decodeRevert((e as any).rpcData, ERRORS) ?? (e as Error).message;
    return { ok: false, txHash: null, revert: rev, events: [], gasUsed: "0", receipt: null };
  }
}

async function callRevert(to: string, data: string, from: string): Promise<string> {
  try {
    await rpc.call({ to, data, from });
    return "reverted (no revert data on re-call)";
  } catch (e) {
    return decodeRevert((e as any).rpcData, ERRORS) ?? (e as any).rpcMessage ?? (e as Error).message;
  }
}

const unlocked = new Set<string>([OWNER.address.toLowerCase(), GOV.address.toLowerCase(), BIDDER.address.toLowerCase()]);
async function ensureUnlocked(a: string): Promise<void> {
  if (unlocked.has(a)) return;
  await rpc.impersonate(a);
  unlocked.add(a);
}

export function decodeReceiptEvents(receipt: Receipt): EventOut[] {
  const out: EventOut[] = [];
  for (const log of receipt.logs) {
    const d = decodeLog(log, EVENTS);
    if (d) out.push({ name: d.name, contract: resolveName(log.address), args: d.args });
    else out.push({ name: "UnknownEvent", contract: resolveName(log.address), args: { topic0: log.topics[0] ?? "0x" } });
  }
  return out;
}

// ----------------------------------------------------------------- trace
export function selectorName(selector: string, atAddress?: string): string {
  const list = SELECTORS.get(selector.toLowerCase());
  if (!list || list.length === 0) return selector;
  if (atAddress) {
    const cn = resolveName(atAddress);
    const match = list.find((s) => s.qualified.startsWith(cn + "."));
    if (match) return match.qualified;
  }
  return list[0].qualified;
}

// ----------------------------------------------------------------- init
export type InitOpts = { reset?: boolean };

export async function initWorld(opts?: InitOpts): Promise<World> {
  // 1. reuse a live, healthy world unless reset requested
  if (!opts?.reset && existsSync(WORLD_JSON)) {
    try {
      const w = JSON.parse(readFileSync(WORLD_JSON, "utf8")) as World;
      rpc = makeRpc(w.rpcUrl);
      const id = await rpc.chainId();
      const cdpCode = await rpc.getCode(w.addresses.cdp);
      if (id === 31337 && cdpCode && cdpCode.length > 4) {
        W = w;
        loadIndexes();
        buildAddrMap();
        // D7: the reuse path is the RISKIER one — a world deployed before a
        // wiring fix still has code at the CDP address, so the liveness checks
        // above pass while the credit-price lever is dead. Re-assert here, and
        // fall through to a fresh boot rather than serving a stale world.
        try {
          await assertCreditPriceLeverLive();
        } catch (e) {
          console.error(`[world] reused world rejected: ${(e as Error).message}`);
          console.error("[world] tearing down the stale anvil and redeploying fresh.");
          // spawnAnvil() does not reclaim PORT, and a still-bound stale anvil
          // answers eth_chainId — the fresh boot would silently deploy onto the
          // old node. Kill it first, then rethrow into the fall-through below.
          await teardownWorld();
          if (w.pid) {
            for (let i = 0; i < 100; i++) {
              try {
                process.kill(w.pid, 0);
              } catch {
                break; // gone
              }
              await new Promise((r) => setTimeout(r, 50));
            }
          }
          throw e;
        }
        return W;
      }
    } catch {
      /* fall through to fresh boot */
    }
  }

  // 2. spawn anvil
  const pid = await spawnAnvil();

  // 3. deploy
  const addresses = await deployAndRecover();

  // 4. build world + indexes
  W = {
    port: PORT,
    pid,
    rpcUrl: RPC_URL,
    chainId: 31337,
    addresses,
    accounts: { owner: OWNER, gov: GOV },
    seededPrice: SEED_PRICE.toString(),
  };
  loadIndexes();
  buildAddrMap();

  // 5. post-deploy setup
  await postDeploySetup();

  // 6. persist
  writeFileSync(WORLD_JSON, JSON.stringify(W, null, 2));

  // 7. credit-price lever must be LIVE before any hypothesis runs (D7).
  //    `setPrice(CDT, …)` writes the Oracle, but the CDP only reads it when
  //    `cdtDenom` is wired. When it is zero the CDP silently serves the peg
  //    constant, the lever is inert, and every creditPrice hypothesis passes
  //    VACUOUSLY — which is exactly how D7 hid (conversion-rate h1/h2/h9 were
  //    not testing what they claimed). Fail the boot instead of producing
  //    confident-looking results from a dead lever.
  await assertCreditPriceLeverLive();

  // 8. mandatory control probe
  const { controlProbe } = await import("./actions.ts");
  const probe = await controlProbe();
  if (!probe.ok) {
    throw new Error(`controlProbe failed: ${JSON.stringify(probe.checks)}`);
  }

  return W;
}

// D7 guard. `Cdp.creditPriceSource()` reports which rung of the credit-price
// ladder is live: 0 = Unconfigured (feed never wired), 1 = Oracle (live read),
// 2 = OracleDegraded (wired but unusable). Only tier 1 makes the CDT lever
// meaningful, so anything else aborts the boot with the reason spelled out.
async function assertCreditPriceLeverLive(): Promise<void> {
  const [denom] = await callRead("Cdp", "cdtDenom", []);
  if (!denom || /^0x0+$/.test(String(denom))) {
    throw new Error(
      "D7: Cdp.cdtDenom is zero — the CDP ignores the CDT oracle and serves the " +
        "peg constant. setPrice(CDT, ...) is INERT and every creditPrice hypothesis " +
        "would pass vacuously. Check that DeployFullSystem._wire calls setCdtDenom.",
    );
  }
  const [source, price] = await callRead("Cdp", "creditPriceSource", []);
  if (Number(source) !== 1) {
    throw new Error(
      `D7: Cdp.creditPriceSource() = ${source} (want 1 = Oracle), price ${price}. ` +
        "0 = Unconfigured (cdtDenom/oracle unset); 2 = OracleDegraded (feed wired " +
        "but unsafe/zero — check postDeploySetup's oracle.addAsset(CDT) + " +
        "setFallbackPrice(CDT)). The CDT lever is not live; refusing to boot.",
    );
  }
}

export async function teardownWorld(): Promise<void> {
  if (W?.pid) {
    try {
      process.kill(W.pid, "SIGTERM");
    } catch {
      /* already gone */
    }
  }
  W = null;
}

// ----------------------------------------------------------------- anvil boot
async function spawnAnvil(): Promise<number> {
  const child = spawn(
    "anvil",
    // --disable-code-size-limit lifts EIP-170 entirely: the full graph has
    // several >24KB contracts (Cdp ~36KB) AND factory-created vaults whose
    // runtime code the deploy CREATEs at estimate time. --code-size-limit
    // 49152 was not enough for those, so disable the check outright.
    ["--port", String(PORT), "--disable-code-size-limit", "--silent"],
    { cwd: REPO_ROOT, detached: true, stdio: "ignore" },
  );
  child.unref();
  const pid = child.pid ?? null;
  // wait until it answers eth_chainId
  const probe = makeRpc(RPC_URL);
  for (let i = 0; i < 200; i++) {
    try {
      const id = await probe.chainId();
      if (id === 31337) {
        rpc = probe;
        return pid!;
      }
    } catch {
      /* not up yet */
    }
    await new Promise((r) => setTimeout(r, 50));
  }
  throw new Error("anvil did not become ready");
}

// ----------------------------------------------------------------- deploy
async function deployAndRecover(): Promise<Record<string, string>> {
  const startMs = Date.now();
  const res = spawnSync(
    "forge",
    [
      "script", "script/DeployFullSystem.s.sol",
      "--rpc-url", RPC_URL,
      "--private-key", OWNER.key,
      "--broadcast", "--skip-simulation", "--slow", "--disable-code-size-limit",
      // full-parallelism solc OOM-kills on this machine (status null); cap it.
      "--threads", "2",
    ],
    { cwd: REPO_ROOT, encoding: "utf8", env: { ...process.env, GOVERNANCE: GOV.address }, timeout: 600000, maxBuffer: 64 * 1024 * 1024 },
  );
  if (res.status !== 0) {
    throw new Error(`forge deploy failed (status ${res.status}):\n${(res.stderr || "").slice(-2000)}\n${(res.stdout || "").slice(-2000)}`);
  }

  // parse fresh broadcast receipts
  const bcast = `${REPO_ROOT}/broadcast/DeployFullSystem.s.sol/31337/run-latest.json`;
  const j = JSON.parse(readFileSync(bcast, "utf8"));
  const creates = (j.transactions as any[]).filter((t) => t.transactionType === "CREATE" && t.contractAddress);
  const byName = new Map<string, string[]>();
  for (const t of creates) {
    const arr = byName.get(t.contractName) ?? [];
    arr.push(t.contractAddress.toLowerCase());
    byName.set(t.contractName, arr);
  }
  const first = (n: string): string => {
    const a = byName.get(n);
    if (!a || a.length === 0) throw new Error(`no ${n} in broadcast receipts`);
    return a[0];
  };
  const addresses: Record<string, string> = {
    cdp: first("Cdp"),
    oracle: first("Oracle"),
    liquidationEngine: first("LiquidationEngine"),
    debt: first("Debt"),
    collateral: first("Collateral"),
    liqQueue: first("LiqQueue"),
    liqEscrow: first("LiquidationEscrow"),
    sellWall: first("UniswapV3SellWallRouter"),
  };
  // disambiguate the MembraneToken creates (CDT / MBRN / WETH / USDC) by symbol()
  const tokens = byName.get("MembraneToken") ?? [];
  for (const tk of tokens) {
    const [sym] = await callReadAt("MembraneToken", tk, "symbol", []);
    if (sym === "WETH") addresses.wethToken = tk;
    else if (sym === "CDT") addresses.cdtToken = tk;
  }
  if (!addresses.wethToken) throw new Error("could not find WETH token by symbol()");
  if (!addresses.cdtToken) throw new Error("could not find CDT token by symbol()");
  (addresses as any)._deployMs = String(Date.now() - startMs);
  return addresses;
}

// ----------------------------------------------------------------- indexes
function loadIndexes(): void {
  const idx = buildEventIndex(INDEX_CONTRACTS);
  EVENTS = idx.events;
  ERRORS = idx.errors;
  // selectors from the code graph (read-only)
  SELECTORS = new Map();
  try {
    const db = new DatabaseSync(GRAPH_DB, { readOnly: true });
    const rows = db.prepare("SELECT selector, qualified FROM symbols WHERE selector IS NOT NULL").all() as any[];
    for (const r of rows) {
      const sel = (r.selector as string).toLowerCase();
      const contract = (r.qualified as string).split(".")[0];
      const arr = SELECTORS.get(sel) ?? [];
      arr.push({ qualified: r.qualified, contract });
      SELECTORS.set(sel, arr);
    }
    db.close();
  } catch {
    /* graph.db optional for trace pretty-names */
  }
}

function buildAddrMap(): void {
  ADDR2NAME = new Map();
  const names: Record<string, string> = {
    cdp: "Cdp", oracle: "Oracle", liquidationEngine: "LiquidationEngine",
    debt: "Debt", collateral: "Collateral", wethToken: "MembraneToken",
    cdtToken: "MembraneToken", mockPool: "MockV3Pool",
  };
  const friendly: Record<string, string> = {
    cdp: "Cdp", oracle: "Oracle", liquidationEngine: "LiquidationEngine",
    debt: "Debt", collateral: "Collateral", wethToken: "WETH", cdtToken: "CDT",
    mockPool: "MockV3Pool",
  };
  for (const k of Object.keys(getWorld().addresses)) {
    if (k.startsWith("_")) continue;
    ADDR2NAME.set(getWorld().addresses[k].toLowerCase(), friendly[k] ?? k);
  }
  void names;
}

// ----------------------------------------------------------------- role helper
export function roleHash(name: string): string {
  return bytesToHex(keccak256(new TextEncoder().encode(name)));
}

// ----------------------------------------------------------------- setup
async function postDeploySetup(): Promise<void> {
  const owner = OWNER.address;
  const gov = GOV.address;

  // (a) grant WETH MINTER_ROLE to owner so the sandbox can mint collateral
  const [minterRole] = await callReadAt("MembraneToken", addr("wethToken"), "MINTER_ROLE", []);
  const grant = await sendWrite("MembraneToken", "grantRole", [minterRole, owner], { sender: owner, addressOverride: addr("wethToken") });
  if (!grant.ok) throw new Error(`grant WETH MINTER_ROLE failed: ${grant.revert}`);

  // (a2) seed the owner with WETH collateral so hypothesis suites can deposit
  //      without a per-suite mint step. Each hypothesis run snapshots before its
  //      actions and reverts after, so this standing balance is restored between
  //      hypotheses. Cdp.deposit does transferFrom(owner) — without a balance the
  //      first action reverts ERC20InsufficientBalance and the whole chain halts
  //      ("observed undefined" for every downstream predicate).
  const SEED_WETH = 1_000_000n * 10n ** 18n;
  const seedWeth = await sendWrite("MembraneToken", "mint", [owner, SEED_WETH], { sender: owner, addressOverride: addr("wethToken") });
  if (!seedWeth.ok) throw new Error(`seed owner WETH failed: ${seedWeth.revert}`);

  // (b) deploy MockV3Pool (token0=WETH, token1=CDT, liquidity=1e18) and force
  //     observe() to revert so the oracle's fallback tier is authoritative —
  //     that gives us an exact, deterministic getPrice via setFallbackPrice.
  const poolArt = loadArtifact("MockV3Pool");
  const ctor = poolArt.abi.find((f: any) => f.type === "constructor");
  const { encodeParams, hexToBytes: _h } = await import("./abi.ts");
  const ctorArgs = encodeParams(ctor.inputs, [addr("wethToken"), addr("cdtToken"), 1000000000000000000n]);
  const initcode = poolArt.bytecode.object + bytesToHex(ctorArgs).slice(2);
  const dep = await rpc.sendTx({ from: owner, data: initcode });
  if (dep.receipt.status !== "0x1" || !dep.receipt.contractAddress) throw new Error("MockV3Pool deploy failed");
  const mockPool = dep.receipt.contractAddress.toLowerCase();
  getWorld().addresses.mockPool = mockPool;
  buildAddrMap();
  const or = await sendWrite("MockV3Pool", "setObserveRevert", [true], { sender: owner, addressOverride: mockPool });
  if (!or.ok) throw new Error(`setObserveRevert failed: ${or.revert}`);

  // (c) register WETH on the oracle (onlyOwner). OracleSource =
  //     (uniswapPool, twapSecs, uniswapInverted, decimals, isUsdPar)
  const src = [mockPool, 3600n, false, 18, false];
  const add = await sendWrite("Oracle", "addAsset", [WETH, src], { sender: owner });
  if (!add.ok) throw new Error(`oracle.addAsset failed: ${add.revert}`);

  // (d) seed the fallback price (onlyGovernance). First set is unbounded.
  const seed = await sendWrite("Oracle", "setFallbackPrice", [WETH, SEED_PRICE], { sender: gov });
  if (!seed.ok) throw new Error(`setFallbackPrice failed: ${seed.revert}`);

  // (e) verify getPrice reads back the seed
  const [price] = await callRead("Oracle", "getPrice", [WETH]);
  if (BigInt(price) !== SEED_PRICE) throw new Error(`oracle getPrice ${price} != seed ${SEED_PRICE}`);
  void _h;

  // (f) price CDT on the oracle (reuse the observe-reverting mock pool so the
  //     fallback tier is authoritative) and seed CDT=1e18. The sell-wall
  //     router's _sellHeldToCdt requires isPriceSafe(WETH) AND isPriceSafe(CDT).
  const addCdt = await sendWrite("Oracle", "addAsset", [CDT, [mockPool, 3600n, false, 18, false]], { sender: owner });
  if (!addCdt.ok) throw new Error(`oracle.addAsset(CDT) failed: ${addCdt.revert}`);
  const seedCdt = await sendWrite("Oracle", "setFallbackPrice", [CDT, 10n ** 18n], { sender: gov });
  if (!seedCdt.ok) throw new Error(`setFallbackPrice(CDT) failed: ${seedCdt.revert}`);

  // (g) deploy the SandboxSwapRouter (Uniswap stand-in) and wire it into the
  //     sell-wall router so the seizure sell lane completes on bare anvil (the
  //     deploy left swapRouter as a dead placeholder). It mints CDT, so grant
  //     it CDT MINTER_ROLE. Then setSwapConfig(WETH, denom, path=WETH|fee|CDT).
  const swapArt = loadArtifact("SandboxSwapRouter");
  const depSwap = await rpc.sendTx({ from: owner, data: swapArt.bytecode.object });
  if (depSwap.receipt.status !== "0x1" || !depSwap.receipt.contractAddress) throw new Error("SandboxSwapRouter deploy failed");
  const swapRouter = depSwap.receipt.contractAddress.toLowerCase();
  getWorld().addresses.swapRouter = swapRouter;
  await sendWrite("MembraneToken", "grantRole", [(await callReadAt("MembraneToken", addr("cdtToken"), "MINTER_ROLE", []))[0], swapRouter], { sender: owner, addressOverride: addr("cdtToken") });
  const path = "0x" + addr("wethToken").slice(2) + "0001f4" + addr("cdtToken").slice(2); // WETH | fee(500) | CDT
  const cfg = await sendWrite("UniswapV3SellWallRouter", "setSwapConfig", [addr("wethToken"), WETH, path], { sender: owner });
  if (!cfg.ok) throw new Error(`setSwapConfig failed: ${cfg.revert}`);
  const setR = await sendWrite("UniswapV3SellWallRouter", "setSwapRouter", [swapRouter], { sender: owner });
  if (!setR.ok) throw new Error(`setSwapRouter failed: ${setR.revert}`);

  // (h) seed a standing LiqQueue bid for WETH from anvil #2 so a liquidation
  //     has an on-chain counterparty. On bare (non-forked) anvil there is no
  //     Uniswap and the sell-wall router's swapRouter is a dead placeholder, so
  //     the sell-wall seizure lane reverts; the LiqQueue lane needs no external
  //     swap. Owner holds CDT DEFAULT_ADMIN_ROLE → can grant itself MINTER and
  //     mint the bid principal. Bidder approves the ESCROW (not the queue) then
  //     submitBid(WETH, premium=0, amount, bidder). See LiqQueue.submitBid.
  const [cdtMinter] = await callReadAt("MembraneToken", addr("cdtToken"), "MINTER_ROLE", []);
  const gm = await sendWrite("MembraneToken", "grantRole", [cdtMinter, owner], { sender: owner, addressOverride: addr("cdtToken") });
  if (!gm.ok) throw new Error(`grant CDT MINTER_ROLE failed: ${gm.revert}`);
  const bidAmount = 500000n * 10n ** 18n; // 5e23 CDT, comfortably below bidThreshold 1e24 → active bid
  const bm = await sendWrite("MembraneToken", "mint", [BIDDER.address, bidAmount], { sender: owner, addressOverride: addr("cdtToken") });
  if (!bm.ok) throw new Error(`mint CDT to bidder failed: ${bm.revert}`);
  const ba = await sendWrite("MembraneToken", "approve", [addr("liqEscrow"), bidAmount], { sender: BIDDER.address, addressOverride: addr("cdtToken") });
  if (!ba.ok) throw new Error(`bidder approve escrow failed: ${ba.revert}`);
  const bid = await sendWrite("LiqQueue", "submitBid", [WETH, 0n, bidAmount, BIDDER.address], { sender: BIDDER.address });
  if (!bid.ok) throw new Error(`submitBid failed: ${bid.revert}`);
}
