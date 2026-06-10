# Track 2B — Transmuter Major Findings (Phase M.2 NOT-FIXED)

Date: 2026-05-11
Scope: three Major findings identified by the Phase M.2 parity recheck as
NOT FIXED in the Solidity port of the Transmuter organ.

## Baseline

- Pre-change: `forge test` 1403/1403 passing.
- Post-change: `forge test` 1408/1408 passing (+5 new tests).

## Files changed

- `contracts/Transmuter.sol` — three new handlers + one helper.
- `contracts/Collateral.sol` — exposed `isValidCollateral(bytes32)` view.
- `contracts/interfaces/IPhaseD.sol` — added `ICdpRepay`; added
  `isValidCollateral` to `ICollateral`.
- `test/Transmuter.t.sol` — 5 new tests + a `MockCdpRepay` helper +
  extended `MockCollateral` with `setInvalid`/`isValidCollateral`.
- `test/invariants/TransmuterInvariants.t.sol` — `MockCollateralI`
  implements the new `isValidCollateral` (always true for fuzz runs).

## P-3 — `repayUserDebt`

Rust ref: `/Users/EBmic/membrane-core/contracts/transmuter/src/contract.rs:1146-1222`
(`execute_repay_user_debt`).

Implementation lives at `Transmuter.sol::repayUserDebt(uint256 positionId,
bytes32 asset, bool junior, uint256 cdtAmount)`.

Strategy: caller's tranche shares are burned down by
`ceildiv(cdtAmount * vault_token_supply, total_staked)` (rounds shares UP so
the user is debited at least `cdtAmount` of stake — rate-non-decreasing
direction). The CDT is then forwarded to the CDP via
`ICdpRepay.repay(positionId, user, cdtAmount, asset)` using `forceApprove`.
Any CDP refund (over-payment branch / debtMinimum guard) is forwarded back
to the user. Side-effects preserve T-3 (senior snapshot materialisation),
T-10 (full-exit join-epoch reset), and T-13 (`userPrincipalBase` decrement).

Tests: `test_repayUserDebt_DebitsUserAndRepaysCdp`,
`test_repayUserDebt_revertsZeroAmount`.

## P-6 — `transferDepositOwnership`

Rust ref: `/Users/EBmic/membrane-core/contracts/transmuter/src/contract.rs:1224-1293`
(`execute_transfer_deposit_ownership`).

Implementation lives at `Transmuter.sol::transferDepositOwnership(address
fromUser, address toUser, bytes32 asset, bool junior, uint256 vtAmount)`.

Auth: `msg.sender == fromUser` (matches the Rust `info.sender == user`
semantics). `toUser != address(0)`, `vtAmount > 0`.

Critical: the receiver INHERITS the SENDER's `seniorJoinedAtEpoch[asset]`
when transferring senior shares. The receiver does NOT get a fresh
`currentEpoch+1` stamp — that would let users dodge the BAD_DEBT_WATERFALL
§5.3 "new entrant" haircut exclusion by laundering through a transfer. If
the receiver already had a senior position with a LATER join-epoch, we
pessimistically keep the OLDER (sender's) epoch.

`_materializeSeniorSnapshots` is called on BOTH parties before the share
move, so a transfer cannot escape a pending epoch snapshot.

Tests: `test_transferDepositOwnership_PreservesEpoch`,
`test_transferDepositOwnership_revertsNotOwner`.

## P-20 — `validateCollateralDenoms`

Rust ref: `/Users/EBmic/membrane-core/contracts/transmuter/src/contract.rs:1652-1673`
(`validate_collateral_denoms`).

Helper: `Transmuter.sol::_requireValidCollateralAsset(bytes32)` calls
`ICollateral(config.collateral_contract).isValidCollateral(asset)` and
reverts with `InvalidCollateralAsset(asset)` if the registry says no. Fails
open when `collateral_contract == address(0)` (matches existing helpers).

Wired into: `enterVault` (head, per Rust:376), `addRevenue`,
`requestTrancheUpdate` (both add + remove sides), `repayUserDebt`, and
`transferDepositOwnership`. Every user-supplied `bytes32 asset` entrypoint
is now gated.

Interface plumbing: `ICollateral.isValidCollateral(bytes32)` was added to
`IPhaseD.sol`; the real `Collateral.sol` returns `assetExists[asset]`. Test
mocks (`MockCollateral`, `MockCollateralI`) were updated.

Test: `test_enterVault_RejectsUnknownCollateralAsset` covers both
`enterVault` and `addRevenue` reject paths against an unregistered asset.

## Solidity port translation rules applied

- Rule 1 (Bank → ERC20): inline `Tokenfactory.pull/send` for CDT refunds in
  `repayUserDebt`.
- Rule 3 (`query_wasm_smart` → IPhaseD): `ICollateral.isValidCollateral`
  replaces the basket query.
- Rule 4 (Reply chain → sync interface call): `ICdpRepay.repay` is a direct
  call from the Transmuter to the CDP (no reply ID indirection).

## Acceptance gate

- `forge build`: clean (warnings unrelated to this change).
- `forge test`: 1408/1408 passing (was 1403; +5 new tests).
