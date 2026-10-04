// Reserve configuration changes over the E3 window: PoolConfigurator events keyed by asset (caps, freeze, pause,
// borrowing, e-mode membership, rate-strategy and rate-data changes; AAVE/interfaces/IPoolConfigurator.sol) and the IR
// strategies' RateDataUpdate events (AAVE/interfaces/IDefaultInterestRateStrategyV2.sol:56-62). The §6.2 pool model
// counts supplies as inflow "only if not frozen and under the supply cap", and the EV-3 end rule reads optimalUsageRatio
// per block, so every change to those inputs is listed with its block.

import { toTopic } from '../../abi.ts';
import { topicOf } from '../../keccak.ts';
import { getLogs, type RpcClient } from '../../rpc.ts';
import { E3_EV } from './selectors.ts';

/** IPoolConfigurator.sol events whose first indexed parameter is the asset (signatures as declared there). */
export const CONFIGURATOR_ASSET_EVENTS: readonly string[] = [
  'ReserveBorrowing(address,bool)', 'ReserveFlashLoaning(address,bool)', 'PendingLtvChanged(address,uint256)',
  'CollateralConfigurationChanged(address,uint256,uint256,uint256)', 'ReserveActive(address,bool)', 'ReserveFrozen(address,bool)',
  'ReservePaused(address,bool)', 'ReserveFactorChanged(address,uint256,uint256)', 'BorrowCapChanged(address,uint256,uint256)',
  'SupplyCapChanged(address,uint256,uint256)', 'LiquidationProtocolFeeChanged(address,uint256,uint256)',
  'LiquidationGracePeriodChanged(address,uint40)', 'LiquidationGracePeriodDisabled(address)',
  'AssetCollateralInEModeChanged(address,uint8,bool)', 'AssetBorrowableInEModeChanged(address,uint8,bool)',
  'AssetLtvzeroInEModeChanged(address,uint8,bool)', 'ReserveInterestRateStrategyChanged(address,address,address)',
  'ReserveInterestRateDataChanged(address,address,bytes)', 'ATokenUpgraded(address,address,address)', 'VariableDebtTokenUpgraded(address,address,address)',
];

export interface ConfigEventRow {
  block: number; tx_hash: string; tx_index: number; log_index: number; emitter: string; event: string; asset: string;
  /** Indexed parameters after the asset, as 32-byte hex. */
  topics_rest: string[];
  /** Non-indexed data as 32-byte words in decimal (static-only events), else null with data_hex set. */
  data_words: string[] | null; data_hex: string | null;
}

export async function pullConfigEvents(c: RpcClient, o: { configurator: string; assets: readonly string[]; fromBlock: number; toBlock: number }): Promise<ConfigEventRow[]> {
  const byTopic = new Map<string, string>(CONFIGURATOR_ASSET_EVENTS.map((s) => [topicOf(s), s]));
  byTopic.set(E3_EV.aaveRateDataUpdate.hash, E3_EV.aaveRateDataUpdate.sig);
  const assetTopics = o.assets.map((a) => toTopic(a));
  const [conf, rate] = await Promise.all([
    getLogs(c, { address: o.configurator, topics: [null, assetTopics], fromBlock: o.fromBlock, toBlock: o.toBlock }),
    // RateDataUpdate from any strategy (the reserve's strategy address can change), keyed by the reserve
    getLogs(c, { topics: [E3_EV.aaveRateDataUpdate.hash, assetTopics], fromBlock: o.fromBlock, toBlock: o.toBlock }),
  ]);
  return [...conf, ...rate].map((l) => {
    const sig = byTopic.get(l.topics[0]!.toLowerCase()) ?? null;
    const dynamic = sig === null || sig.includes('bytes)') || sig.includes('string');
    const data = l.data.slice(2);
    const words = !dynamic && data.length % 64 === 0 ? Array.from({ length: data.length / 64 }, (_, i) => BigInt('0x' + data.slice(i * 64, i * 64 + 64)).toString()) : null;
    return {
      block: Number(BigInt(l.blockNumber)), tx_hash: l.transactionHash.toLowerCase(), tx_index: Number(BigInt(l.transactionIndex)), log_index: Number(BigInt(l.logIndex)),
      emitter: l.address.toLowerCase(), event: sig ?? `unknown:${l.topics[0]}`, asset: ('0x' + l.topics[1]!.slice(26)).toLowerCase(),
      topics_rest: l.topics.slice(2).map((t) => t.toLowerCase()), data_words: words, data_hex: words === null ? l.data.toLowerCase() : null,
    };
  }).sort((a, b) => a.block - b.block || a.log_index - b.log_index);
}
