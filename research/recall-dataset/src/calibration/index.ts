// Public surface of the calibration module: validation gate 1 against the oct10 census (spec §8.2, §8.1, §7.2).
//   censusData.ts        — loaders for the committed census files (evidence.json, prices-1m.json)
//   censusCompat.ts      — mechanism = census_compat: row → walk input around the vendored census engine
//   gate1.ts             — runGate1 (tier = committed), runCensusRows (any engine, rung-0 mechanism correction)
//   rawCensus.ts         — the census input stage ported onto the owner's raw pull (sources/oct10.ts), tier = raw
//   gate1Raw.ts          — runGate1Raw / gate1RawForBuild (tier = raw): the re-run, census_compat, the committed audit
//   oct10Crosscheck.ts   — the owner's raw pull vs the E1 chain pull (data/chain/e1)
//   vendor/              — membrane-app evm-migration @ 28c674d1: curePath.ts / membrane.ts / types.ts verbatim;
//                          buildEvidence.ts = scripts/build-evidence.ts adapted in paths and imports only
//                          (vendorBuildEvidence.ts re-makes it)
export * from './censusData.ts';
export * from './censusCompat.ts';
export * from './gate1.ts';
export * from './rawCensus.ts';
export * from './gate1Raw.ts';
export * from './oct10Crosscheck.ts';
export { DelayTimer, cureWalk } from './vendor/curePath.ts';
export type { CureWalkInput, CureWalkResult, CureOutcome, DelayAction, DelayTimerOptions } from './vendor/curePath.ts';
export { membraneRepayValue, applyDebtMinimum } from './vendor/membrane.ts';
export { buildEvidence } from './vendor/buildEvidence.ts';
export type { BuildEvidenceInput, BuildEvidenceOutput, UnroundedEvidenceRow } from './vendor/buildEvidence.ts';
