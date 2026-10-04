// Public surface of the calibration module: validation gate 1 against the oct10 census (spec §8.2, §8.1, §7.2).
//   censusData.ts   — loaders for the committed census files (evidence.json, prices-1m.json)
//   censusCompat.ts — mechanism = census_compat: committed-file row rebuild around the vendored census engine
//   gate1.ts        — runGate1 (tier = committed), runCensusRows (any engine, rung-0 mechanism correction)
//   vendor/         — membrane-app evm-migration @ 28c674d1 curePath.ts / membrane.ts / types.ts, verbatim
export * from './censusData.ts';
export * from './censusCompat.ts';
export * from './gate1.ts';
export { DelayTimer, cureWalk } from './vendor/curePath.ts';
export type { CureWalkInput, CureWalkResult, CureOutcome, DelayAction, DelayTimerOptions } from './vendor/curePath.ts';
export { membraneRepayValue, applyDebtMinimum } from './vendor/membrane.ts';
