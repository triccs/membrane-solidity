// Post-launch Membrane event pull (spec §7.3 :879-885): the logs that `recall_log` and `recall_legs` are built from.
// Event declarations on master 32056e97 (contracts/ unchanged at this branch's HEAD):
//   LiquidationEngine.sol:654-656 LiquidationOutcomeFinalized(uint256 indexed positionId, address indexed owner,
//     LiquidationOutcome outcome, uint256 debtRepaid); enum LiquidationOutcome :244-251 (uint8 in the ABI)
//   LiquidationEngine.sol:657 LiquidationTimerStarted(uint256 indexed positionId, address indexed owner, uint64 startTime)
//   LiquidationEngine.sol:668 VenueRecalled(uint256 indexed positionId, address indexed venue, uint256 recalled)
//   LiquidationEngine.sol:672 VenueRecallSkipped(uint256 indexed positionId, address indexed venue, bytes32 reason);
//     reasons emitted at :1420 "banned", :1431 "no_gas_view", :1442 "view_revert", :1459 "no_gas_call",
//     :1480 "call_revert", :1493 "zero_delta"
//   LiquidationEngine.sol:680 CallerFeePaid(uint256 indexed positionId, address indexed caller, bytes32 indexed asset, uint256 amount)
//   Cdp.sol:949 VenueLiquidationFailed(uint256 indexed positionId, address indexed venue, uint64 bannedUntil)
//   Cdp.sol:952 VenueRecallSucceeded(uint256 indexed positionId, address indexed venue, uint256 amountRecalled)
//   vaults/CuratorVault.sol:435 RecallServed(address indexed user, uint256 requested, uint256 sent)
//   Transmuter.sol:759-766 Transmuted(address indexed sender, address indexed recipient, bool cdtIn,
//     uint256 offeredAmount, uint256 receivedAmount, uint256 fee)
// Nothing is deployed yet; these run after launch against FORK_URL.

import { decodeLog, eventSignature, type AbiValue, type EventParam } from '../abi.ts';
import { topicOf } from '../keccak.ts';
import { getLogs, type Log, type RpcClient } from '../rpc.ts';

const P = (type: string, name: string, indexed = false): EventParam => ({ type, name, indexed });

export const MEMBRANE_EVENTS: Readonly<Record<string, readonly EventParam[]>> = {
  LiquidationOutcomeFinalized: [P('uint256', 'positionId', true), P('address', 'owner', true), P('uint8', 'outcome'), P('uint256', 'debtRepaid')],
  LiquidationTimerStarted: [P('uint256', 'positionId', true), P('address', 'owner', true), P('uint64', 'startTime')],
  VenueRecalled: [P('uint256', 'positionId', true), P('address', 'venue', true), P('uint256', 'recalled')],
  VenueRecallSkipped: [P('uint256', 'positionId', true), P('address', 'venue', true), P('bytes32', 'reason')],
  CallerFeePaid: [P('uint256', 'positionId', true), P('address', 'caller', true), P('bytes32', 'asset', true), P('uint256', 'amount')],
  VenueLiquidationFailed: [P('uint256', 'positionId', true), P('address', 'venue', true), P('uint64', 'bannedUntil')],
  VenueRecallSucceeded: [P('uint256', 'positionId', true), P('address', 'venue', true), P('uint256', 'amountRecalled')],
  RecallServed: [P('address', 'user', true), P('uint256', 'requested'), P('uint256', 'sent')],
  Transmuted: [P('address', 'sender', true), P('address', 'recipient', true), P('bool', 'cdtIn'), P('uint256', 'offeredAmount'), P('uint256', 'receivedAmount'), P('uint256', 'fee')],
};

/** LiquidationEngine.sol:244-251, in declaration order. */
export const LIQUIDATION_OUTCOMES = ['Pending', 'Immediate', 'BrokeWindow', 'DelayExpired', 'TimerStarted', 'SavedByDelay'] as const;

/** VenueRecallSkipped reasons (LiquidationEngine.sol:1420-1493). */
export const SKIP_REASONS = ['banned', 'no_gas_view', 'view_revert', 'no_gas_call', 'call_revert', 'zero_delta'] as const;

export const MEMBRANE_TOPICS: Readonly<Record<string, string>> = Object.fromEntries(
  Object.entries(MEMBRANE_EVENTS).map(([name, params]) => [name, topicOf(eventSignature(name, params))]),
);

/** bytes32 short string ("banned") → text, trailing zeros dropped. */
export function bytes32ToText(b: string): string {
  const h = b.startsWith('0x') ? b.slice(2) : b;
  let s = '';
  for (let i = 0; i < h.length; i += 2) {
    const c = parseInt(h.slice(i, i + 2), 16);
    if (c === 0) break;
    s += String.fromCharCode(c);
  }
  return s;
}

export interface MembraneEvent {
  name: string; address: string; block: number; txHash: string; logIndex: number; fields: Record<string, AbiValue>;
  /** Derived: outcome label, skip reason text. */
  label?: string;
}

export function decodeMembraneLog(l: Log): MembraneEvent | null {
  const t0 = (l.topics[0] ?? '').toLowerCase();
  const name = Object.keys(MEMBRANE_TOPICS).find((k) => MEMBRANE_TOPICS[k] === t0);
  if (!name) return null;
  const fields = decodeLog(name, MEMBRANE_EVENTS[name]!, l);
  const ev: MembraneEvent = {
    name, address: l.address.toLowerCase(), block: Number(BigInt(l.blockNumber)), txHash: l.transactionHash,
    logIndex: Number(BigInt(l.logIndex)), fields,
  };
  if (name === 'LiquidationOutcomeFinalized') ev.label = LIQUIDATION_OUTCOMES[Number(fields.outcome as bigint)] ?? 'unknown';
  if (name === 'VenueRecallSkipped') ev.label = bytes32ToText(fields.reason as string);
  return ev;
}

/** All §7.3 events from the given contracts in [from, to], decoded and in chain order. */
export async function pullMembraneRecallEvents(c: RpcClient, addresses: readonly string[], fromBlock: number, toBlock: number): Promise<MembraneEvent[]> {
  const logs = await getLogs(c, { address: [...addresses], topics: [Object.values(MEMBRANE_TOPICS)], fromBlock, toBlock });
  return logs.map(decodeMembraneLog).filter((e): e is MembraneEvent => e !== null);
}
