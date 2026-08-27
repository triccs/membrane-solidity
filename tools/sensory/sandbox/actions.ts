// actions.ts — the mutating action library. Pinned API from CONTRACT-SANDBOX.md.
// Amounts are bigint-as-string in/out (with tolerant "Ne18" shorthand parsing).

import {
  initWorld, teardownWorld, getWorld, getRpc, addr, callRead, callReadAt,
  sendWrite, assertChain, setSenderOverride, OWNER, GOV, SEED_PRICE, WETH,
  type World, type WriteResult, type EventOut,
} from "./world.ts";
import { strToBytes32, encodeCall, findFunction, loadArtifact, hexToBytes } from "./abi.ts";
import { positionCore, oraclePrice, tokenBalance, denomBytes, getTimer } from "./observe.ts";

export { initWorld, teardownWorld } from "./world.ts";

// ----------------------------------------------------------------- types
export type ActionResult = {
  ok: boolean;
  txHash: string | null;
  revert: string | null;
  events: EventOut[];
  stateDiff: Record<string, { before: string; after: string }>;
  gasUsed: string;
};

// ----------------------------------------------------------------- helpers
export function parseAmount(s: string | bigint | number): bigint {
  if (typeof s === "bigint") return s;
  const str = String(s).trim();
  const m = str.match(/^(\d+(?:\.\d+)?)e(\d+)$/i);
  if (m) {
    const mant = m[1];
    const exp = parseInt(m[2], 10);
    const [i, f = ""] = mant.split(".");
    if (f.length > exp) throw new Error(`too many decimals in ${str}`);
    return BigInt(i + f) * 10n ** BigInt(exp - f.length);
  }
  if (/^\d+$/.test(str)) return BigInt(str);
  if (/^0x[0-9a-fA-F]+$/.test(str)) return BigInt(str);
  throw new Error(`cannot parse amount: ${str}`);
}

type ProbeSet = Record<string, () => Promise<string>>;
async function withDiff(reads: ProbeSet, run: () => Promise<WriteResult>): Promise<{ wr: WriteResult; diff: Record<string, { before: string; after: string }> }> {
  const before: Record<string, string> = {};
  for (const k of Object.keys(reads)) before[k] = await safe(reads[k]);
  const wr = await run();
  const after: Record<string, string> = {};
  for (const k of Object.keys(reads)) after[k] = await safe(reads[k]);
  const diff: Record<string, { before: string; after: string }> = {};
  for (const k of Object.keys(reads)) diff[k] = { before: before[k], after: after[k] };
  return { wr, diff };
}
async function safe(f: () => Promise<string>): Promise<string> {
  try { return await f(); } catch { return "n/a"; }
}
function toResult(wr: WriteResult, diff: Record<string, { before: string; after: string }>): ActionResult {
  return { ok: wr.ok, txHash: wr.txHash, revert: wr.revert, events: wr.events, stateDiff: diff, gasUsed: wr.gasUsed };
}

// WETH is the only genesis collateral; map denom→ERC20 for approvals.
function denomToToken(denom: string): string {
  const d = denom.startsWith("0x") ? denom : strToBytes32(denom);
  if (d === WETH) return addr("wethToken");
  throw new Error(`no token mapping for denom ${denom}`);
}
async function ensureApproval(token: string, owner: string, spender: string, need: bigint): Promise<void> {
  const [allow] = await callReadAt("MembraneToken", token, "allowance", [owner, spender]);
  if (BigInt(allow) >= need) return;
  const max = (1n << 256n) - 1n;
  await sendWrite("MembraneToken", "approve", [spender, max], { sender: owner, addressOverride: token });
}

// ----------------------------------------------------------------- sender
export function asAccount(address: string): { sender: string } {
  setSenderOverride(address);
  return { sender: address };
}
export function clearSender(): void {
  setSenderOverride(null);
}
export async function impersonate(args: { address: string }): Promise<{ funded: boolean }> {
  await assertChain();
  await getRpc().impersonate(args.address);
  await getRpc().setBalance(args.address, 10n ** 18n);
  return { funded: true };
}

// ----------------------------------------------------------------- mint
export async function mintCollateral(args: { denom: string; to: string; amount: string; sender?: string }): Promise<ActionResult> {
  await assertChain();
  const token = denomToToken(args.denom);
  const amount = parseAmount(args.amount);
  const { wr, diff } = await withDiff(
    { [`bal.${args.to}`]: () => tokenBalance(token, args.to) },
    () => sendWrite("MembraneToken", "mint", [args.to, amount], { sender: args.sender ?? OWNER.address, addressOverride: token }),
  );
  return toResult(wr, diff);
}

// ----------------------------------------------------------------- deposit
export async function deposit(args: {
  positionId: string; owner: string; funds: { denom: string; amount: string }[]; sender?: string;
}): Promise<ActionResult & { positionId: string }> {
  await assertChain();
  const sender = (args.sender ?? args.owner).toLowerCase();
  const fundsEnc = args.funds.map((f) => [denomBytes(f.denom), parseAmount(f.amount)]);

  // approvals: sender must have approved Cdp to pull each collateral token
  for (const f of args.funds) {
    const token = denomToToken(f.denom);
    await ensureApproval(token, sender, addr("cdp"), parseAmount(f.amount));
  }

  // resolve the final position id via a staticcall (deposit returns it)
  const depFn = findFunction(loadArtifact("Cdp").abi, "deposit", 3);
  const data = encodeCall(depFn, [BigInt(args.positionId), args.owner, fundsEnc]);
  let finalId = args.positionId;
  try {
    const ret = await getRpc().call({ to: addr("cdp"), data, from: sender });
    const [id] = (await import("./abi.ts")).decodeReturn(depFn, ret);
    finalId = BigInt(id).toString();
  } catch {
    /* simulation failed; keep given id, real tx will report the revert */
  }

  const owner = args.owner;
  const { wr, diff } = await withDiff(
    {
      "position.debt": async () => (await positionCore(finalId, owner)).debt,
      "position.collateralTotal": async () => (await positionCore(finalId, owner)).collateralTotal,
      "position.currentLtv": async () => (await positionCore(finalId, owner)).currentLtv,
      [`weth.${sender}`]: () => tokenBalance(addr("wethToken"), sender),
    },
    () => sendWrite("Cdp", "deposit", [BigInt(args.positionId), args.owner, fundsEnc], { sender, argCount: 3 }),
  );
  return { ...toResult(wr, diff), positionId: wr.ok ? finalId : args.positionId };
}

// ----------------------------------------------------------------- borrow
export async function borrow(args: { positionId: string; asset: string; amount: string; owner?: string; sender?: string }): Promise<ActionResult> {
  await assertChain();
  const owner = args.owner ?? args.sender ?? OWNER.address;
  const sender = (args.sender ?? owner).toLowerCase();
  const amount = parseAmount(args.amount);
  const { wr, diff } = await withDiff(
    {
      "position.debt": async () => (await positionCore(args.positionId, owner)).debt,
      "position.currentLtv": async () => (await positionCore(args.positionId, owner)).currentLtv,
      [`cdt.${owner}`]: () => tokenBalance(addr("cdtToken"), owner),
    },
    () => sendWrite("Cdp", "increaseDebt", [BigInt(args.positionId), denomBytes(args.asset), amount], { sender, argCount: 3 }),
  );
  return toResult(wr, diff);
}

// ----------------------------------------------------------------- repay
export async function repay(args: { positionId: string; owner: string; amount: string; asset: string; sender?: string }): Promise<ActionResult> {
  await assertChain();
  const sender = (args.sender ?? args.owner).toLowerCase();
  const amount = parseAmount(args.amount);
  await ensureApproval(addr("cdtToken"), sender, addr("cdp"), amount);
  const { wr, diff } = await withDiff(
    {
      "position.debt": async () => (await positionCore(args.positionId, args.owner)).debt,
      "position.currentLtv": async () => (await positionCore(args.positionId, args.owner)).currentLtv,
      [`cdt.${args.owner}`]: () => tokenBalance(addr("cdtToken"), args.owner),
    },
    () => sendWrite("Cdp", "repay", [BigInt(args.positionId), args.owner, amount, denomBytes(args.asset)], { sender }),
  );
  return toResult(wr, diff);
}

// ----------------------------------------------------------------- withdraw
export async function withdraw(args: { positionId: string; funds: { denom: string; amount: string }[]; owner?: string; sender?: string }): Promise<ActionResult> {
  await assertChain();
  const owner = args.owner ?? args.sender ?? OWNER.address;
  const sender = (args.sender ?? owner).toLowerCase();
  const fundsEnc = args.funds.map((f) => [denomBytes(f.denom), parseAmount(f.amount)]);
  const { wr, diff } = await withDiff(
    {
      "position.collateralTotal": async () => (await positionCore(args.positionId, owner)).collateralTotal,
      "position.currentLtv": async () => (await positionCore(args.positionId, owner)).currentLtv,
      [`weth.${owner}`]: () => tokenBalance(addr("wethToken"), owner),
    },
    () => sendWrite("Cdp", "withdraw", [BigInt(args.positionId), fundsEnc], { sender, argCount: 2 }),
  );
  return toResult(wr, diff);
}

// ----------------------------------------------------------------- warpTime
export async function warpTime(args: { seconds: string | number }): Promise<{ timestamp: string }> {
  await assertChain();
  await getRpc().increaseTime(Number(args.seconds));
  const ts = await getRpc().blockTimestamp();
  return { timestamp: ts.toString() };
}

// ----------------------------------------------------------------- setPrice
// Drives oracle.getPrice(denom) to the exact requested 1e18 value. The mock
// pool's observe() is forced to revert (setup), so the oracle uses its fallback
// tier — setFallbackPrice is exact. Post-first-set jumps are capped at
// maxDeviationPct (5%), so we step in ~3.8% increments toward the target and
// reset the circuit breaker if a step ever trips it (cbTrip=10%, so it won't
// under 3.8% steps, but we guard anyway). Reads getPrice back every time.
export async function setPrice(args: { denom: string; price1e18: string; sender?: string }): Promise<{ applied: string; readBack: string }> {
  await assertChain();
  const gov = args.sender ?? GOV.address;
  const d = denomBytes(args.denom);
  const target = parseAmount(args.price1e18);
  const [, , validRaw] = await callRead("Oracle", "fallbackPrices", [d]);
  const [curRaw] = await callRead("Oracle", "fallbackPrices", [d]);
  let prev = Boolean(validRaw) ? BigInt(curRaw) : 0n;

  let wroteTarget = false;
  for (let guard = 0; guard < 200; guard++) {
    let next: bigint;
    if (prev === 0n) next = target;
    else if (target > prev) next = min(target, (prev * 104n) / 100n);
    else if (target < prev) next = max(target, (prev * 100n) / 104n);
    else break;
    const wr = await sendWrite("Oracle", "setFallbackPrice", [d, next], { sender: gov });
    if (!wr.ok) throw new Error(`setFallbackPrice(${next}) failed: ${wr.revert}`);
    const [tripped] = await callRead("Oracle", "circuitBreaker", [d]);
    if (tripped) await sendWrite("Oracle", "resetCircuitBreaker", [d], { sender: gov });
    prev = next;
    if (next === target) { wroteTarget = true; break; }
  }
  // If target already equalled the cached price we wrote nothing; refresh it so
  // the fallback's updatedAt = now. The oracle rejects stale fallback reads
  // after fallbackStalenessS=600s (e.g. a warpTime staled the prior seed).
  if (!wroteTarget) {
    await sendWrite("Oracle", "setFallbackPrice", [d, target], { sender: gov });
  }
  const [readBack] = await callRead("Oracle", "getPrice", [d]);
  return { applied: target.toString(), readBack: BigInt(readBack).toString() };
}
function min(a: bigint, b: bigint): bigint { return a < b ? a : b; }
function max(a: bigint, b: bigint): bigint { return a > b ? a : b; }

// ----------------------------------------------------------------- runLiquidation
// DEVIATION from the pinned "LE.liquidate 2-arg": we call Cdp.liquidate(pid,
// owner) — the external orchestrator that invokes the engine AND reconciles the
// position's stored collateral/debt accounting afterward (Cdp.sol:2061,
// _applyPartialLiquidation/_closePositionFully). Calling LiquidationEngine.
// liquidate directly runs the seizure cascade (moves tokens) but leaves the
// CDP position accounting untouched, so no collateral delta is observable —
// which defeats the acceptance ("seized amount read back as collateral delta").
// Cdp.liquidate is the faithful end-to-end entrypoint.
export async function runLiquidation(args: { positionId: string; owner: string; sender?: string }): Promise<ActionResult> {
  await assertChain();
  const sender = (args.sender ?? OWNER.address).toLowerCase();
  const { wr, diff } = await withDiff(
    {
      "position.collateralTotal": async () => (await positionCore(args.positionId, args.owner)).collateralTotal,
      "position.debt": async () => (await positionCore(args.positionId, args.owner)).debt,
      "position.currentLtv": async () => (await positionCore(args.positionId, args.owner)).currentLtv,
      "timer.active": async () => String((await getTimer(args.positionId, args.owner))?.active ?? false),
      "timer.expiresAt": async () => (await getTimer(args.positionId, args.owner))?.expiresAt ?? "0",
      [`cdt.liquidator.${sender}`]: () => tokenBalance(addr("cdtToken"), sender),
    },
    () => sendWrite("Cdp", "liquidate", [BigInt(args.positionId), args.owner], { sender, argCount: 2 }),
  );
  return toResult(wr, diff);
}

// ----------------------------------------------------------------- setPositionOperator
// Wraps the REAL Cdp entrypoint, verified against out/Cdp.sol/Cdp.json:
//   function setPositionOperator(address operator, bool approved) external
// (Cdp.sol:1124-1128). No auth beyond `msg.sender` being the granting owner —
// the flag is written to positionOperator[msg.sender][operator], so the tx MUST
// be sent AS the position owner. `sender` therefore defaults to positionOwner;
// an explicit `sender` override is honoured verbatim (that is exactly the
// adversarial case: a non-owner trying to grant itself operator rights, which
// keys under the caller instead and must NOT authorize the owner's position).
// stateDiff reads the flag back through the public mapping getter
// `positionOperator(address,address) view returns (bool)` (auto-generated from
// Cdp.sol:578, present in the compiled ABI) — no raw storage-slot math needed.
export async function setPositionOperator(args: {
  positionOwner: string; operator: string; approved: boolean | string; sender?: string;
}): Promise<ActionResult> {
  await assertChain();
  const owner = args.positionOwner;
  const sender = (args.sender ?? owner).toLowerCase();
  const approved = parseBool(args.approved);
  const readFlag = (o: string) => async () =>
    String((await callRead("Cdp", "positionOperator", [o, args.operator]))[0]);
  const probes: ProbeSet = { [`positionOperator.${owner.toLowerCase()}.${args.operator.toLowerCase()}`]: readFlag(owner) };
  // When the caller is not the owner the write lands under the CALLER's row;
  // probe that row too so the misdirection is visible in the diff.
  if (sender !== owner.toLowerCase()) {
    probes[`positionOperator.${sender}.${args.operator.toLowerCase()}`] = readFlag(sender);
  }
  const { wr, diff } = await withDiff(
    probes,
    () => sendWrite("Cdp", "setPositionOperator", [args.operator, approved], { sender, argCount: 2 }),
  );
  return toResult(wr, diff);
}

// ----------------------------------------------------------------- setInstantLiquidationMode
// Wraps the REAL LiquidationEngine entrypoint, verified against
// out/LiquidationEngine.sol/LiquidationEngine.json:
//   function setInstantLiquidationMode(uint256 positionId, bool instant) external
// (LiquidationEngine.sol:688-699).
//
// DEVIATION from the task's sketched `{enabled, sender?}`: the function is NOT
// owner/governance gated and is NOT global. It is SELF-KEYED and PER-POSITION —
// the flag is stored at `_timerKey(msg.sender, positionId)` (LE.sol:689,697), so
// there is no governance account to default to. `positionId` is therefore
// required, and `sender` defaults to the position owner (OWNER from world.json)
// rather than GOV. `enabled` is accepted as an alias for `instant`.
//
// The guard (LE.sol:690-696) reverts ModeChangeWhileAtRisk when a timer is armed
// or currentLtv > avgMaxLtv. We deliberately do NOT clear the timer, move the
// price, or otherwise defeat it: a revert is a legitimate observation and comes
// back decoded in ActionResult.revert. The stateDiff carries the timer/LTV
// probes so a refusal is self-explaining.
export async function setInstantLiquidationMode(args: {
  positionId: string; instant?: boolean | string; enabled?: boolean | string;
  owner?: string; sender?: string;
}): Promise<ActionResult> {
  await assertChain();
  const raw = args.instant ?? args.enabled;
  if (raw === undefined) throw new Error("setInstantLiquidationMode: pass `instant` (alias `enabled`)");
  const instant = parseBool(raw);
  const owner = (args.owner ?? args.sender ?? OWNER.address).toLowerCase();
  // The flag keys off msg.sender, so the effective key-owner IS the sender.
  const sender = (args.sender ?? owner).toLowerCase();
  const { wr, diff } = await withDiff(
    {
      [`instantMode.${sender}.${args.positionId}`]: async () =>
        String((await callRead("LiquidationEngine", "instantLiquidationMode", [sender, BigInt(args.positionId)]))[0]),
      "position.currentLtv": async () => (await positionCore(args.positionId, sender)).currentLtv,
      "timer.active": async () => String((await getTimer(args.positionId, sender))?.active ?? false),
      "timer.expiresAt": async () => (await getTimer(args.positionId, sender))?.expiresAt ?? "0",
    },
    () => sendWrite("LiquidationEngine", "setInstantLiquidationMode", [BigInt(args.positionId), instant], { sender, argCount: 2 }),
  );
  return toResult(wr, diff);
}

function parseBool(v: boolean | string | number): boolean {
  if (typeof v === "boolean") return v;
  if (typeof v === "number") return v !== 0;
  const s = String(v).trim().toLowerCase();
  if (s === "true" || s === "1") return true;
  if (s === "false" || s === "0" || s === "") return false;
  throw new Error(`cannot parse boolean: ${v}`);
}

// ----------------------------------------------------------------- snapshot
export async function snapshot(): Promise<{ id: string }> {
  await assertChain();
  return { id: await getRpc().snapshot() };
}
export async function revertTo(args: { id: string }): Promise<{ ok: boolean }> {
  await assertChain();
  return { ok: await getRpc().revert(args.id) };
}

// ----------------------------------------------------------------- controlProbe
// Mandatory in initWorld: chainId==31337, getPrice==seed, and a throwaway
// mint→deposit→borrow→repay round-trip on a snapshot that is reverted after.
export async function controlProbe(): Promise<{ ok: boolean; checks: Record<string, string> }> {
  const checks: Record<string, string> = {};
  let ok = true;

  try {
    checks.chainId = String(await assertChain());
  } catch (e) {
    return { ok: false, checks: { chainId: (e as Error).message } };
  }

  const [price] = await callRead("Oracle", "getPrice", [WETH]);
  if (BigInt(price) === SEED_PRICE) checks.getPrice = `ok ${price}`;
  else { checks.getPrice = `MISMATCH ${price} != ${SEED_PRICE}`; ok = false; }

  const owner = OWNER.address;
  const snap = await getRpc().snapshot();
  try {
    const oneWeth = 10n ** 18n;
    const mintR = await sendWrite("MembraneToken", "mint", [owner, oneWeth], { sender: owner, addressOverride: addr("wethToken") });
    checks.mint = mintR.ok ? "ok" : `FAIL ${mintR.revert}`;
    ok &&= mintR.ok;

    await ensureApproval(addr("wethToken"), owner, addr("cdp"), oneWeth);
    await ensureApproval(addr("cdtToken"), owner, addr("cdp"), 10n ** 30n);

    const dep = await deposit({ positionId: "0", owner, funds: [{ denom: "WETH", amount: oneWeth.toString() }] });
    checks.deposit = dep.ok ? `ok pid=${dep.positionId}` : `FAIL ${dep.revert}`;
    ok &&= dep.ok;
    const pid = dep.positionId;

    const bor = await borrow({ positionId: pid, asset: "WETH", amount: (100n * 10n ** 18n).toString(), owner });
    checks.borrow = bor.ok ? "ok" : `FAIL ${bor.revert}`;
    ok &&= bor.ok;

    // Repay to ZERO. Interest accrues a few wei between borrow and repay, so
    // repaying only the borrowed principal leaves dust below DEBT_MINIMUM
    // (reverts). Read the live debt, mint the owner a small CDT buffer (owner
    // holds CDT MINTER after setup), and repay debt+buffer — excess is refunded.
    const liveDebt = BigInt((await positionCore(pid, owner)).debt);
    const repayAmt = liveDebt + 10n ** 18n;
    await sendWrite("MembraneToken", "mint", [owner, repayAmt], { sender: owner, addressOverride: addr("cdtToken") });
    const rep = await repay({ positionId: pid, owner, amount: repayAmt.toString(), asset: "WETH" });
    checks.repay = rep.ok ? "ok" : `FAIL ${rep.revert}`;
    ok &&= rep.ok;
  } finally {
    await getRpc().revert(snap);
  }

  return { ok, checks };
}

// re-export observers so consumers have one import surface
export { positionState, readStorage, lastEvents, traceLastTx } from "./observe.ts";
