# Whole-liquidation gas — measured, not assumed

**Date:** 2026-11-12. **Tag:** Q68. **Owner ruling (2026-11-12):** "We need to be fully measuring whole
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

## Numbers (2026-11-12, forge 1.5.1, this branch)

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
