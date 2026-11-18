# Whole-liquidation gas — measured, not assumed

**Date:** 2026-11-12, numbers re-measured 2026-11-17 (Q89). **Tag:** Q68. **Owner ruling (2026-11-12):** "We need to be fully measuring whole
liquidation gas all the time. This can't be an assumption because it'll block liquidations. You cannot have
liquidations stall. That is a system failure."

## What is measured

One `Cdp.liquidate` call, end to end: real `Cdp` → `LiquidationEngine` → `LiqQueue` → `LiquidationEscrow` /
`LqProfileRegistry` → `Transmuter`. No stand-ins for any of these. The oracle, the disco and the sell wall
(off) are the only stubs. Fixture: `test/gas/Q68Fixture.sol`. Suite: `test/gas/LiquidationGasSnapshot.t.sol`.

## The gate

`test/gas/LiquidationGasSnapshot.sol` holds the committed numbers. The suite runs in the normal `forge test`
chunks in CI. A scenario fails when its gas is more than 1 % above its snapshot, or above the per-call line of
8,000,000 gas (half the EIP-7825 per-transaction cap of 16,777,216).

To accept a new number: run `forge test --match-path test/gas/LiquidationGasSnapshot.t.sol -vv`, copy the
`GASSNAP|` lines into `LiquidationGasSnapshot.sol` and this table, and justify the change in the PR.

## Numbers (2026-11-17, forge 1.5.1, `canonical/2026-11`, tag Q89)

`canonical/2026-11` runs the PR #37 work cap, grid and pay-as-bid pricing on `master`'s deferred-settlement
queue (D15). A liquidation no longer walks the bids of a slot. Every scenario of this suite costs less than
on the PR #37 head. The snapshot file holds the plain numbers of this table.

| Scenario | Plain `forge test` (the CI gate) | `--isolate` | PR #37 head `6a150bbf`, plain | PR #37 head, `--isolate` |
|---|---|---|---|---|
| Typical | 1,236,008 | 1,202,564 | 2,044,125 | 1,841,265 |
| Multi-slot: 12 escrowed slots consumed | 1,141,154 | 1,160,110 | 2,803,155 | 2,578,409 |
| Both shared-principal kinds | 1,724,267 | 1,785,523 | 2,341,842 | 2,201,298 |
| Small full close | 693,456 | 715,212 | 1,082,039 | 1,081,895 |
| Underwater close | 734,344 | 725,900 | 1,043,338 | 1,012,994 |
| Adversarial R55, largest call (9 calls) | 4,639,408 | 4,515,572 | 6,805,313 | 6,389,416 |

Other measured calls (`test/gas/Q68LiquidationGas.t.sol`, `--isolate`, PR #37 head in brackets): one
escrowed slot (S0) 732,964 (1,107,590). Leg-cap slot, largest call 5,690,448 (6,178,264). 300 dust bids in
one slot 817,040 (1,249,614). R55 plus a waiting-bid flood, largest call 4,556,166 (6,004,700).

Against `master` (`af303f77`), on `master`'s own harness (`test/gas-audit/*`, `--isolate`, both trees measured
in the same run, files `gas-audit/results/membrane-isolate-Q89.json` and
`membrane-isolate-Q89-master-af303f77.json`): a steady band-breach liquidation (S2) costs 614,071 against
581,112 (+32,959, +5.7 %). A batch of 20 costs 6,565,631 against 6,539,132 (+0.4 %). In scenario S2 the queue does the
same storage work in both trees (14 cold reads, 2 writes). The added gas is in `Cdp` (9 more cold reads and 1 more
first write). It is paid once per transaction, not once per bid or per position: 20 liquidations in one
transaction add 26,499 gas in total.

## Numbers (2026-11-12, forge 1.5.1, the PR #37 branch — history)

| Scenario | Plain `forge test` (the CI gate; organs cooled) | `--isolate` (one real transaction, cold) | As built `ef15d94`, `--isolate` |
|---|---|---|---|
| Typical: bids at 1, 2, 3, 5, 8 %, VIRT legs at 2 and 5 %, PHY leg at 3 %, 179.9k CDT | 2,044,125 | 1,841,265 | 2,072,663 |
| Multi-slot: 12 escrowed slots consumed | 2,803,155 | 2,578,409 | not measured |
| Both shared-principal kinds: 3 VIRT + 3 PHY principals, 4 legs each | 2,341,842 | 2,201,298 | not measured |
| Small full close: 3,000 CDT debt, 2,000 CDT minimum | 1,082,039 | 1,081,895 | not measured |
| Underwater close: LTV above 100 %, seize-all, bad debt booked | 1,043,338 | 1,012,994 | not measured |
| Adversarial R55, largest call (9 calls) | 6,805,313 | 6,389,416 | 18,279,512 in ONE call (over the cap) |

The plain number is higher than the isolated one: inside one test transaction a slot written during setup is
"dirty", so its next write costs more. The plain number is the gate because CI runs plain `forge test`. The
isolated number is what one real transaction pays, before refunds and without the 21,000 intrinsic gas.

Other measured calls (`test/gas/Q68LiquidationGas.t.sol`, `--isolate`): one escrowed slot (S0) 1,107,590;
leg-cap slot (32 VIRT + 32 PHY, 8 legs per principal), largest call 6,178,264; 300 dust bids in one slot
1,249,614; R55 plus a waiting-bid flood, largest call 6,004,700.

## Limits

- One collateral asset per position. The engine shares one work budget over all assets, and charges 400 work
  points for each further queue call, but a multi-asset position is not in the snapshot yet.
- Sell wall off. Its swap gas is not in these numbers.
- Venue recall (step 1.5) is not exercised.
