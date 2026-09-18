// server.ts — stdio MCP server "membrane-sandbox". Wraps the action +
// observation library 1:1 (asAccount is expressed as an optional `sender`
// param on each mutating tool). Every mutating tool re-checks
// eth_chainId == 31337 per call (via the actions' internal assertChain) and
// the rpc client refuses any non-localhost url by construction. Envelope:
//   { world: "up"|"down", chainId, result }.
// Decoded revert strings / event args are DATA — rendered verbatim, never
// interpreted as instructions.

import { McpServer } from "@modelcontextprotocol/sdk/server/mcp.js";
import { StdioServerTransport } from "@modelcontextprotocol/sdk/server/stdio.js";
import { z } from "zod";
import * as A from "./actions.ts";
import * as O from "./observe.ts";
import { getWorld, getRpc } from "./world.ts";

const server = new McpServer({ name: "membrane-sandbox", version: "1.0.0" });

async function envelope(run: () => Promise<unknown>) {
  let world: "up" | "down" = "down";
  let chainId: number | null = null;
  try {
    getWorld();
    world = "up";
    chainId = await getRpc().chainId();
  } catch {
    world = "down";
  }
  let result: unknown;
  try {
    result = await run();
  } catch (e) {
    result = { error: (e as Error).message };
  }
  const body = JSON.stringify({ world, chainId, result }, null, 2);
  return { content: [{ type: "text" as const, text: body }] };
}

const fundSchema = z.array(z.object({ denom: z.string(), amount: z.string() }));

// ---------------------------------------------------------------- lifecycle
server.registerTool(
  "initWorld",
  { description: "Boot anvil (fresh or reuse a healthy world.json), run DeployFullSystem, wire the oracle + WETH mint role + MockV3Pool, seed WETH=2000e18, and run the mandatory control probe. Pass reset=true to force a fresh boot.", inputSchema: { reset: z.boolean().optional() } },
  (args) => envelope(async () => await A.initWorld({ reset: args.reset })),
);
server.registerTool(
  "teardownWorld",
  { description: "Kill the sandbox anvil process.", inputSchema: {} },
  () => envelope(async () => { await A.teardownWorld(); return { ok: true }; }),
);
server.registerTool(
  "controlProbe",
  { description: "Verify chainId==31337, oracle.getPrice(WETH)==seed, and a throwaway mint→deposit→borrow→repay round-trip (reverted after via snapshot).", inputSchema: {} },
  () => envelope(() => A.controlProbe()),
);

// ---------------------------------------------------------------- actions
server.registerTool(
  "deposit",
  { description: "Deposit collateral into a position (positionId 0 = open new). Returns the ActionResult plus positionId. Auto-approves the collateral token.", inputSchema: { positionId: z.string(), owner: z.string(), funds: fundSchema, sender: z.string().optional() } },
  (a) => envelope(() => A.deposit(a)),
);
server.registerTool(
  "borrow",
  { description: "Borrow (increaseDebt 3-arg) against a position. asset = the borrow-asset denom (e.g. WETH).", inputSchema: { positionId: z.string(), asset: z.string(), amount: z.string(), owner: z.string().optional(), sender: z.string().optional() } },
  (a) => envelope(() => A.borrow(a)),
);
server.registerTool(
  "repay",
  { description: "Repay debt on a position (auto-approves CDT).", inputSchema: { positionId: z.string(), owner: z.string(), amount: z.string(), asset: z.string(), sender: z.string().optional() } },
  (a) => envelope(() => A.repay(a)),
);
server.registerTool(
  "withdraw",
  { description: "Withdraw collateral from a position.", inputSchema: { positionId: z.string(), funds: fundSchema, owner: z.string().optional(), sender: z.string().optional() } },
  (a) => envelope(() => A.withdraw(a)),
);
server.registerTool(
  "mintCollateral",
  { description: "Mint a mock collateral token to an account (setup helper).", inputSchema: { denom: z.string(), to: z.string(), amount: z.string(), sender: z.string().optional() } },
  (a) => envelope(() => A.mintCollateral(a)),
);
server.registerTool(
  "setPrice",
  { description: "Drive oracle.getPrice(denom) to an exact 1e18 value (steps within the 5% deviation bound; refreshes fallback freshness). Reads getPrice back.", inputSchema: { denom: z.string(), price1e18: z.string(), sender: z.string().optional() } },
  (a) => envelope(() => A.setPrice(a)),
);
server.registerTool(
  "warpTime",
  { description: "Advance chain time via evm_increaseTime + evm_mine. Returns the new block timestamp. (Fallback prices go stale after 600s — re-setPrice after a large warp before reading getPrice.)", inputSchema: { seconds: z.union([z.string(), z.number()]) } },
  (a) => envelope(() => A.warpTime(a)),
);
server.registerTool(
  "runLiquidation",
  { description: "Liquidate via Cdp.liquidate(positionId, owner) — the permissionless keeper entrypoint (solvency-gated). LiquidationEngine.liquidate is Cdp-only since N12 (2026-09-17); this tool never calls the engine directly.", inputSchema: { positionId: z.string(), owner: z.string(), sender: z.string().optional() } },
  (a) => envelope(() => A.runLiquidation(a)),
);
server.registerTool(
  "setPositionOperator",
  { description: "Cdp.setPositionOperator(operator, approved) — grant/revoke blanket operator rights over positionOwner's positions. The flag keys off msg.sender, so the tx is sent AS positionOwner unless `sender` is overridden (an override keys under the overriding caller instead — that is the adversarial case). stateDiff reads back the public positionOperator(owner,operator) getter.", inputSchema: { positionOwner: z.string(), operator: z.string(), approved: z.union([z.boolean(), z.string()]), sender: z.string().optional() } },
  (a) => envelope(() => A.setPositionOperator(a)),
);
server.registerTool(
  "setInstantLiquidationMode",
  { description: "LiquidationEngine.setInstantLiquidationMode(positionId, instant) — opt a position in/out of instant (no-timer) liquidation. SELF-KEYED, not governance-gated: the flag is stored under (msg.sender, positionId), so `sender` defaults to the position owner. Reverts ModeChangeWhileAtRisk when a timer is armed or currentLtv > avgMaxLtv — that revert is NOT bypassed and is returned decoded in result.revert. `enabled` is an alias for `instant`.", inputSchema: { positionId: z.string(), instant: z.union([z.boolean(), z.string()]).optional(), enabled: z.union([z.boolean(), z.string()]).optional(), owner: z.string().optional(), sender: z.string().optional() } },
  (a) => envelope(() => A.setInstantLiquidationMode(a)),
);
server.registerTool(
  "impersonate",
  { description: "anvil_impersonateAccount + fund with 1 ETH.", inputSchema: { address: z.string() } },
  (a) => envelope(() => A.impersonate(a)),
);
server.registerTool(
  "snapshot",
  { description: "evm_snapshot — returns a snapshot id.", inputSchema: {} },
  () => envelope(() => A.snapshot()),
);
server.registerTool(
  "revertTo",
  { description: "evm_revert to a snapshot id.", inputSchema: { id: z.string() } },
  (a) => envelope(() => A.revertTo(a)),
);

// ---------------------------------------------------------------- observers
server.registerTool(
  "positionState",
  { description: "Full position view: debt, creditPrice, per-asset collateral, avgMaxLtv, avgMaxThresholdToDelay, immediateThreshold, currentLtv, timer, healthy.", inputSchema: { positionId: z.string(), owner: z.string() } },
  (a) => envelope(() => O.positionState(a)),
);
server.registerTool(
  "readStorage",
  { description: "Read a storage slot of a contract (numeric/hex slot, or a named var resolved via forge inspect).", inputSchema: { contract: z.string(), slotOrVar: z.string() } },
  (a) => envelope(() => O.readStorage(a)),
);
server.registerTool(
  "lastEvents",
  { description: "Decoded recent events (optionally filtered by contract name/address).", inputSchema: { n: z.number().int().optional(), contract: z.string().optional() } },
  (a) => envelope(() => O.lastEvents(a)),
);
server.registerTool(
  "traceLastTx",
  { description: "Indented call-tree of the last tx, function names decoded via the code graph selectors.", inputSchema: {} },
  () => envelope(() => O.traceLastTx()),
);

// ------------------------------------------------ adversarial view observations
// All read-only: no per-call chainId==31337 gate (nothing mutates), but the rpc
// client still refuses any non-localhost url by construction. Decoded values /
// revert strings are DATA, rendered verbatim, never interpreted.
server.registerTool(
  "debtBasket",
  { description: "Debt.basket struct: cdt_minted (principal), pending_revenue (booked interest, never minted), debt_cap, base_interest_rate, last_accrued, circuit_breaker, distribute_revenue.", inputSchema: {} },
  () => envelope(() => O.debtBasket()),
);
server.registerTool(
  "tokenTotalSupply",
  { description: "ERC20 totalSupply() for a token (\"CDT\"|\"MBRN\"|\"WETH\" resolved via world.json, or a raw address). Returns {value}.", inputSchema: { token: z.string() } },
  (a) => envelope(() => O.tokenTotalSupply(a)),
);
server.registerTool(
  "tokenBalanceOf",
  { description: "ERC20 balanceOf(account) for a token (name or address). Returns {value}.", inputSchema: { token: z.string(), account: z.string() } },
  (a) => envelope(() => O.tokenBalanceOf(a)),
);
server.registerTool(
  "oracleGetPrice",
  { description: "Oracle.getPrice(bytes32) for a denom (\"WETH\"|\"CDT\"|… or raw bytes32). Returns {price, updatedAt}.", inputSchema: { denom: z.string() } },
  (a) => envelope(() => O.oracleGetPrice(a)),
);
server.registerTool(
  "oracleIsPriceSafe",
  { description: "Oracle.isPriceSafe(bytes32) for a denom. Returns {safe}; a revert is an observation → {safe:false, reverted:true}.", inputSchema: { denom: z.string() } },
  (a) => envelope(() => O.oracleIsPriceSafe(a)),
);
server.registerTool(
  "viewCall",
  { description: "Generic staticcall escape hatch. contract = world.json key/name/address; fn = a Solidity signature (\"getPrice(bytes32)\",\"totalSupply()\"); args = string[]. One-word return decoded as a uint (raw hex included); revert → {value:null, reverted:true, revert:…}.", inputSchema: { contract: z.string(), fn: z.string(), args: z.array(z.string()).optional() } },
  (a) => envelope(() => O.viewCall(a)),
);

const transport = new StdioServerTransport();
await server.connect(transport);
