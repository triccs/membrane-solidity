// sUSDe cooldown puller (spec §5 :626-628: "E3 and E4 must read cooldownDuration() at the event block"; §6.2
// "Cooldown asset" row :696). ETHENA = ethena-labs/bbp-public-assets@f3e56d5f06:contracts/contracts (bug-bounty copy,
// not checked against deployed bytecode, spec §15).
//   uint24 public cooldownDuration (ETHENA/StakedUSDeV2.sol:26); cooldownEnd = block.timestamp + cooldownDuration
//   (:101,114); 0 means cooldown off and ERC-4626 withdraw/redeem are allowed (:28-37,84).
//   CooldownDurationUpdated(uint24 previousDuration, uint24 newDuration) (ETHENA/interfaces/IStakedUSDeCooldown.sol:15).
//   convertToAssets (EIP-4626) gives the NAV mark (spec §6.4 :738).

import type { VenueStateRow } from '../../schema.ts';
import { decodeLog, type EventParam } from '../abi.ts';
import { getBlockTimestamps, getLogs, type RpcClient } from '../rpc.ts';
import { blankVenueStateRow, callMany, maybe, must, units } from './common.ts';
import { EV, FN } from './selectors.ts';

/** ASSUMPTION (not code-backed): USDe at $1 for the NAV mark in USD. */
export const USDE_USD = 1;

export async function pullSusdeCooldown(c: RpcClient, o: { susde: string; venueId: string; usdeUsd?: number }, block: number, ts?: number): Promise<{ row: VenueStateRow; cooldownS: number; navUsdePerShare: number | null; labels: string[] }> {
  const [cd, nav] = await callMany(c, [
    { to: o.susde, sig: FN.cooldownDuration.sig, returns: ['uint24'] },
    { to: o.susde, sig: FN.convertToAssets.sig, args: [10n ** 18n], returns: ['uint256'] },
  ], block);
  const cooldownS = Number(must(cd!, 'cooldownDuration')[0] as bigint);
  const n = maybe(nav!);
  const navUsdePerShare = n ? units(n[0] as bigint, 18) : null;
  const blockTs = ts ?? (await getBlockTimestamps(c, [block])).get(block)!;
  const row = blankVenueStateRow(o.venueId, block, blockTs);
  row.cooldown_s = cooldownS;
  row.nav_px_usd = navUsdePerShare === null ? null : navUsdePerShare * (o.usdeUsd ?? USDE_USD);
  const labels = [`sUSDe ${o.susde} at block ${block}`];
  if (o.usdeUsd === undefined) labels.push('assumption USDE_USD=1');
  return { row, cooldownS, navUsdePerShare, labels };
}

const P = (type: string, name: string, indexed = false): EventParam => ({ type, name, indexed });
export const SUSDE_EVENTS = { CooldownDurationUpdated: [P('uint24', 'previousDuration'), P('uint24', 'newDuration')] } as const;

/** CooldownDurationUpdated history in [from, to]. */
export async function pullSusdeCooldownHistory(c: RpcClient, susde: string, fromBlock: number, toBlock: number): Promise<{ block: number; previousS: number; newS: number }[]> {
  const logs = await getLogs(c, { address: susde, topics: [EV.cooldownDurationUpdated.hash], fromBlock, toBlock });
  return logs.map((l) => {
    const d = decodeLog('CooldownDurationUpdated', SUSDE_EVENTS.CooldownDurationUpdated, l);
    return { block: Number(BigInt(l.blockNumber)), previousS: Number(d.previousDuration as bigint), newS: Number(d.newDuration as bigint) };
  });
}
