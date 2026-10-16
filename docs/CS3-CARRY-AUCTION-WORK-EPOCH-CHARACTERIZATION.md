# Carry auction work epoch: source characterization

**Date:** 2026-10-16. **Status:** proposed source-linked review only; no production edit or replacement acceptance. No compiler, machine proof, compiled negative control or receipt regression was run for this artifact.

## Question and premises

For a genuine `AuctionStreaming4626` child and its own immutable `AsyncExitLedger`, does `workEpoch == ticketCount` hold after successful calls and at externally observable callback cutpoints? This is an equality of two existing commitments, not authorization to remove either one, a gas-saving claim, or activation of a dormant family. The candidate remains conditional under `docs/CS3-CARRY-PRELIMINARY-SIMPLIFICATION.md:642–658`.

The child constructs `new AsyncExitLedger(address(this))` and stores its address immutably (`contracts/vaults/AuctionStreaming4626.sol:79,174`). The ledger binds immutable `VAULT` and rejects every mutating caller other than that child (`contracts/vaults/AsyncExitLedger.sol:81,95–103,381–382`). The premise is an unmodified deployment from the genuine factory/template with no storage corruption or code substitution. It excludes arbitrary lookalikes whose getters merely claim matching factory/ledger values.

The factory checks reconstructed creation code against `type(AuctionStreaming4626).creationCode`, deploys it with CREATE2 and records configuration/runtime membership (`contracts/vaults/AuctionStreaming4626Factory.sol:77–85,102–115`). `isFactoryTerminal` checks the recorded configuration mapping and current runtime hash (`:140–144`). The child’s `factory=msg.sender` alone is insufficient authentication (`contracts/vaults/AuctionStreaming4626.sol:162`): an unregistered direct constructor deployment is outside this authenticated-family claim. This characterization does not prove any external admission consumer performs those checks.

## Induction and callback cutpoints

Let `e` be stored child `workEpoch`, and `c` be its bound ledger’s `ticketCount`. Both start at zero (`contracts/vaults/AuctionStreaming4626.sol:93`; `contracts/vaults/AsyncExitLedger.sol:82`). Inspecting all writes finds one child epoch assignment and one ledger count increment, both on the child start path; receipt, settlement and re-kick operations do not open a new ticket (`AuctionStreaming4626.sol:408–411,491–507,572–577`; `AsyncExitLedger.sol:175,212–220,268–287,333–357`).

| Accepted transition | Preservation of `e=c` |
|---|---|
| Start, immediate terminal or delayed | Controller-only, nonreentrant `startExit` requires no active ticket, computes checked `epoch=e+1`, and derives the work root from that local epoch (`AuctionStreaming4626.sol:330–348`). It calls ledger `open` exactly once, which performs checked `++ticketCount`; then it burns shares and stores `workEpoch=epoch` (`:408–411`; `AsyncExitLedger.sol:155–175`). Thus `(n,n)` becomes `(n+1,n+1)`. Immediate settlement and delayed active-state installation do not change either counter (`AuctionStreaming4626.sol:418–426`). |
| Partial progress, including zero-receipt objective progress | `checkpointExit` retains the existing ticket; it may record a positive receipt or observe reduced remaining units. It rejects unchanged nonterminal native state with no receipt. Neither counter changes (`AuctionStreaming4626.sol:479–507`). |
| Terminal completion | Settles that same ticket and clears active state without changing either counter (`AuctionStreaming4626.sol:501–507,679–686`). |
| Re-kick | Changes attempt/key/deadline on the existing ticket, increments attempt/state indexes, and preserves work root/epoch and ticket count (`AuctionStreaming4626.sol:524–578`; `AsyncExitLedger.sol:268–287`). Attempt identity is not a work epoch or ticket identity. |
| Cancellation | Not a reachable family operation: fixed capability `0x19` excludes `CANCELLABLE=0x04`; no child cancel entry point exists. Ledger cancellation requires that capability and exact vault authorization (`AuctionStreaming4626.sol:24,150`; `AsyncExitLedger.sol:86,298–306,381–382`). No cancellation policy is introduced here. |
| Other child operations | Deposit/unsupported ERC4626 and transfer paths do not write either counter (`AuctionStreaming4626.sol:278–326,581–592`). |

The counters are not equal at every instruction. The following interval matters:

```text
start: native venue/token observations and callbacks       (e,c)=(n,n)
  └─ own ledger.open → validate, increment, store, emit     (n,n+1)
      └─ return → internal _burn/_update → store workEpoch  (n+1,n+1)
          └─ settle / physical receipt transfer callbacks (n+1,n+1)
```

`AsyncExitLedger.open` has no external callback: its validation/helpers, storage writes and event emission call no outside contract (`AsyncExitLedger.sol:155–210,375–382,395–404`). After it returns, the only operation before epoch assignment is `_burn`. The child’s `_update` calls the pinned ERC20 implementation internally; that implementation changes balances/supply and emits `Transfer`, with no external call (`AuctionStreaming4626.sol:410–411,589–592`; `lib/openzeppelin-contracts/contracts/token/ERC20/ERC20.sol:176–203,229–234`). Logs do not execute callbacks. Hence an adversarial venue/token can observe equality before this interval or after it, but cannot execute a callback inside it. Reentrant mutations are additionally blocked by the child’s nonreentrant entry points; direct ledger writes from a hostile venue/controller fail exact-vault authorization. The induction therefore covers existing external getter observations at these call cutpoints, not arbitrary debug-trace intermediate states.

A reverted start, progress or re-kick rolls back that invocation’s writes, including nested native/token state; a caller catching the revert does not retain those reverted writes. This includes failure after both counters increment, such as the physical transfer or post-send balance/share checks (`AuctionStreaming4626.sol:428–431,508–511`). Checked arithmetic does not introduce a successful unequal boundary: under `e=c`, both next increments require the same uint256 successor. If already at the maximum, the local `e+1` rejects before opening; every other later checked failure also rolls back. The argument does not promise equal gas use or out-of-gas behavior after a prospective getter substitution.

## Scope and remaining gates

This is a source-linked induction over the inspected deployment/auth graph and present transition code. It does not establish compiled artifact identity, instruction equivalence, a machine-checked proof, counterfeit acceptance behavior in all consumers, or receipt correctness. A future family characterization must still execute immediate/delayed/partial/terminal cycles, repeated re-kicks, rollback, hostile callbacks and genuine-versus-counterfeit provenance; cancellation remains explicitly unsupported. A targeted wrong-epoch negative control must leave an independent ordinary lifecycle viable while rejecting identity/key mismatches. Those runtime/negative-control requirements remain unexecuted here. No source substitution, storage removal, economics decision or gas acceptance follows automatically.

## Exact inspected source pins

The companion [SOURCE_PINS.json](experiments/carry-auction-work-epoch/SOURCE_PINS.json) records original absolute local paths and byte counts. The preliminary-simplification pin is the inspected pre-crosslink documentation baseline: applying the proposed link-only edit changes that document’s hash without changing protocol premises. The five contract/dependency source pins are unchanged. SHA-256 pins:

| File | SHA-256 |
|---|---|
| `contracts/vaults/AuctionStreaming4626.sol` | `332974906ac21f25c1feb65e89724bdf136b554735f983b5814d77b2c206c42a` |
| `contracts/vaults/AsyncExitLedger.sol` | `4e6bc0035a9dfda40480984642c7be0ec572d35401f60f6a1e60acee9c698018` |
| `contracts/vaults/AuctionStreaming4626Factory.sol` | `ecf00e1c02b594bd3541bbe5364726f35b58f7ce43280b8d8c632e35022adf5b` |
| `contracts/interfaces/IAuctionStreaming4626.sol` | `4339d4af2ad324059f2dd84f6c56ccd183a7ccb911a6637bbac807871831895e` |
| `lib/openzeppelin-contracts/contracts/token/ERC20/ERC20.sol` | `50f34ae16a067a41c2c1091445d11d63788e54c717677cb6d6b0e4cdea2ad21d` |
| `docs/CS3-CARRY-PRELIMINARY-SIMPLIFICATION.md` | `4c59709ec518064cbd061bea8bedbcbc9c191c5fe9013ed7c7786462a80012c0` |
