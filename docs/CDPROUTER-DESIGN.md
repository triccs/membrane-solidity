# CdpRouter Feasibility — Design Memo (Workstream W4)

**Date:** 2026-07-06 · **Implementation update:** 2026-09-10
**Scope:** PORT-ONLY, stateless periphery flows that preserve position ownership and
CuratorVault attribution while composing Cdp and CuratorAllocator actions atomically.

**Status: IMPLEMENTED.** The feasibility analysis below is retained as historical design
provenance. Its pre-implementation statements and proposed diff are superseded by this update.

## Implementation update (owner-approved 2026-09-10)

- `Cdp.positionOperator[owner][operator]` remains the opt-in authorization used by
  `increaseDebt` and `withdraw`; outbound CDT and collateral remain owner-targeted
  (`contracts/Cdp.sol:_authorizedFor`, `increaseDebt`, `withdraw`).
- `Cdp.permitPositionOperator` adds EIP-712 first-use authorization with a per-owner nonce and
  deadline. The signed payload binds owner, operator, approval value, nonce, deadline, chain id,
  and Cdp deployment address. Invalid signer, wrong operator/domain, expiry, and direct replay
  revert (`contracts/Cdp.sol:permitPositionOperator`, `DOMAIN_SEPARATOR`).
- `CdpRouter.depositBorrowAndAllocate` consumes that permit when approval is not already live,
  pulls permitted collateral, creates or reuses a position owned by the caller, borrows CDT to
  that owner, pulls the freshly minted CDT under ERC-2612 permit/allowance, and calls
  `CuratorAllocator.allocateFor(positionId, owner, vault, amount)`. Vault shares, allocator
  principal, the position binding, carry coverage, and the bounded recall pointer are all
  attributed to the owner (`contracts/periphery/CdpRouter.sol:depositBorrowAndAllocate`).
- Public relay of the operator permit cannot deny service: if the desired approval is already
  live, the router skips re-consuming the stale signature. Direct Cdp replay still fails.
- Router custody assertions compare every touched token's exit balance to its entry balance.
  Unsolicited donated dust therefore cannot globally block the router, while any balance change
  caused by the active flow still reverts (`contracts/periphery/CdpRouter.sol:_assertBalanceUnchanged`).
- `DeployFullSystem` deploys one immutable router bound to the canonical Cdp, CDT, and
  CuratorAllocator and asserts those three addresses during deploy conformance
  (`script/DeployFullSystem.s.sol:_assertConformance`).
- Focused coverage is `test/CdpRouter.t.sol`: new/existing position success, owner/share/principal
  attribution, direct replay plus relayed-permit fallback, expiry, wrong signer/operator/owner,
  wrong deployment and chain domains, donated-dust continuity, and legacy router behavior.

---

## Historical verdict (superseded)

**Router possible today: PARTIALLY — and NOT for either requested end-to-end flow.**

| Cdp action | Auth gate | Fund direction | Router-delegatable today? |
|---|---|---|---|
| `deposit(id, positionOwner, funds)` | funds pulled from `msg.sender`; position credited to `positionOwner` param | tokens IN from caller | **YES** |
| `repay(id, positionOwner, amount, asset)` | position matched by `positionOwner` param; CDT pulled from `msg.sender` | CDT IN from caller | **YES** |
| `increaseDebt(...)` (both overloads) | `p.owner == msg.sender` | CDT OUT to `msg.sender` | **NO** |
| `withdraw(id, funds)` | `p.owner == msg.sender` | collateral OUT to `msg.sender` | **NO** |

- **`depositAndBorrow`** needs `deposit` (OK) + `increaseDebt` (blocked). ❌ not possible today.
- **`repayAndWithdraw`** needs `repay` (OK) + `withdraw` (blocked). ❌ not possible today.

The two "outbound" actions (borrow, withdraw) are hard-gated to the position owner AND pay
out to `msg.sender`. A router is not the owner, so both revert. There is **no operator /
delegate / approval mechanism** anywhere in `Cdp.sol` or the access-control layer that a
router could use without a Cdp change.

A router *could* trivially work if it **owned** the positions itself (create → deposit →
borrow as owner → forward CDT). That is rejected: the user would not own or control their own
position, defeating the purpose and breaking every other owner-gated action (withdraw,
setAffiliate, close, register venue). Not a real solution.

---

## Findings (contract:line evidence)

### 1. Authorization model — who may act on a position

- **`deposit`** — `Cdp.sol:968`. Signature `deposit(uint256 positionId, address positionOwner, Fund[] funds)`.
  - New position (id `0`) is minted **owned by the `positionOwner` param, NOT `msg.sender`**:
    `np.owner = positionOwner` (`Cdp.sol:991`), pushed to `userPositionIds[positionOwner]` (`Cdp.sol:988`).
  - Existing position must match the param owner: `existing.owner != positionOwner` reverts (`Cdp.sol:997`).
  - Collateral is pulled from **`msg.sender`** (`Cdp.sol:1037` custody clone / `Cdp.sol:1040` pooled).
  - **⇒ A third party (router) CAN deposit into someone else's position, and CAN create a
    position owned by the user while funding it from the router in the same tx.** Delegation-friendly.

- **`increaseDebt` (3-arg)** — `Cdp.sol:1208`. Gate: `p.owner != msg.sender` reverts (`Cdp.sol:1215`).
  CDT minted to **`msg.sender`**: `debtContract.mintBorrow(msg.sender, amount)` (`Cdp.sol:1305`).
  **⇒ Router cannot borrow FROM someone else's position.**

- **`increaseDebt` (5-arg fixed-rate/peg overload)** — `Cdp.sol:1359`. Same gate `p.owner != msg.sender` (`Cdp.sol:1368`).
  Non-peg branch mints to `msg.sender`; peg branch mints to `address(this)` then
  `transmuterForPeg.transmute(true, amount, msg.sender)` forwards USDC to **`msg.sender`**
  (`Cdp.sol:1523`, `Cdp.sol:1531`). **⇒ Also blocked.**

- **`withdraw`** — `Cdp.sol:1097`. Gate: `p.owner != msg.sender` reverts (`Cdp.sol:1105`).
  Collateral pushed to **`msg.sender`**: custody clone `pushOut(msg.sender, ...)` (`Cdp.sol:1161`)
  / pooled `Tokenfactory.send(token, msg.sender, ...)` (`Cdp.sol:1165`). **⇒ Router cannot withdraw.**

- **`repay`** — `Cdp.sol:1659`. Signature `repay(uint256 positionId, address positionOwner, uint256 amount, bytes32 borrowAsset)`.
  Gate matches the **`positionOwner` param**, not the caller: `p.owner != positionOwner` reverts (`Cdp.sol:1666`).
  CDT pulled from **`msg.sender`** (`Cdp.sol:1689`); over-payment refunded to `msg.sender` (`Cdp.sol:1692`).
  **⇒ Anyone (incl. a router) can repay another user's debt** (permissionless "pay down someone's vault").
  Delegation-friendly. (No custody risk to the owner — funds only flow IN.)

### 2. Position creation — id 0 mints to `owner` param

Confirmed above: `deposit(0, user, funds)` from a router mints a position **owned by `user`**,
funded from the **router** (`Cdp.sol:985-991`). This is exactly what a router needs for the
deposit leg.

### 3. CDT flow on `increaseDebt`

Minted to **`msg.sender`** in all branches (`Cdp.sol:1305`, `Cdp.sol:1523`/`1531`). If the auth
gate were relaxed, CDT would land on the router (which could forward it) — but the gate is the
blocker, so today the router cannot reach the mint at all.

### 4. Membrane access control — no delegation hook

`contracts/lib/AccessControl.sol` is a **two-role protocol-admin layer only**: `owner` +
`governance` (AccessControl.sol:23-24), with a 14d+2d timelock (`requestConfigChange` /
`executeConfigChange`, AccessControl.sol:205-245) and modifiers `onlyOwner` / `onlyGovernance` /
`onlyOwnerOrGovernance` (AccessControl.sol:98-111). **No per-user/per-position operator,
delegate, or approval primitive exists.** Grep of the full `Cdp.sol` for
`operator|delegate|approvedFor|onBehalf|positionOperator|setApproval` produced only one hit
(`Cdp.sol:399`, the EIP-1167 USDC-custody `delegatecall` impl target — unrelated).

Adjacent mechanisms checked and ruled out as delegation paths:
- **`setAffiliate`** (`Cdp.sol:2282`) — owner-gated fee-attribution tag; grants **no** position control.
- **`registerDeploymentVenue` / `repayUserDebt`** — venue recall is **liquidation-only** and
  `onlyEngine`-gated (`applyVenueRecall`, `Cdp.sol:2508-2510`; `repayUserDebt` called only from
  `LiquidationEngine.sol:987`). It writes off debt, never egresses collateral to a third party.
  Not a router path.

### Reentrancy / call-sequencing

`deposit`, `withdraw`, both `increaseDebt` overloads, and `repay` are all `external` +
`nonReentrant` (`Cdp.sol:968-970`, `1097-1099`, `1208-1210`, `1359-1365`, `1659-1661`). The guard
is per-call, so a router issuing **sequential** external calls into Cdp within one tx opens/closes
a fresh lock each time and does not deadlock. (A router must never try to re-enter Cdp from within
a Cdp callback, but the two flows are plain sequential calls, so this is a non-issue.)

---

## Router interface sketch

Assumes ERC-2612 permit on CDT/collateral (MembraneToken gains `ERC20Permit` in W3). `permit`
lets the router pull tokens with a signature instead of a prior `approve`, halving wallet prompts.
Two designs depending on whether the Cdp diff in §5 lands.

### If the §5 operator diff lands (recommended target)

```solidity
interface ICdpRouter {
    struct PermitData { uint256 value; uint256 deadline; uint8 v; bytes32 r; bytes32 s; }

    // Collateral in -> position(user) created/topped-up -> borrow -> CDT to user.
    // Preconditions: user has approved this router as a Cdp operator
    //   (cdp.setPositionOperator(router, true)) once, ahead of time.
    function depositAndBorrow(
        uint256 positionId,          // 0 to create
        CdpInternal.Fund[] calldata funds,
        bytes32 borrowAsset,
        uint256 borrowAmount,
        PermitData[] calldata collateralPermits   // optional per-collateral 2612 permits
    ) external returns (uint256 finalPositionId);

    // CDT in -> repay -> withdraw collateral -> collateral to user.
    function repayAndWithdraw(
        uint256 positionId,
        uint256 repayAmount,
        bytes32 borrowAsset,
        CdpInternal.Fund[] calldata withdrawFunds,
        PermitData calldata cdtPermit              // optional CDT 2612 permit
    ) external;
}
```

Router body (depositAndBorrow): for each collateral, `permit` (if provided) → `transferFrom`
user→router → `approve(cdp, amt)` → `cdp.deposit(positionId, user, funds)`; then
`cdp.increaseDebt(finalPositionId, borrowAsset, borrowAmount)` — with the §5 diff this mints
**directly to the position owner (user)**, so the router never custodies CDT.

Router body (repayAndWithdraw): `cdtPermit` → pull CDT user→router → `approve(cdp, amt)` →
`cdp.repay(positionId, user, amt, asset)`; then `cdp.withdraw(positionId, withdrawFunds)` — with
the §5 diff, collateral is pushed **directly to the owner (user)**.

### If NO Cdp change (today) — what the router CAN do

Only a **`depositOnly` / `repayOnly`** convenience wrapper (both permissionless legs), each with
permit support. It CANNOT borrow or withdraw for the user. This is marginal UX value (a single
Cdp call already does each), so **shipping a router before the §5 diff is not worthwhile.**

---

## Proposed minimal `Cdp.sol` diff (PROPOSAL ONLY — not applied; Cdp.sol is WIP)

Goal: a per-position operator approval so a router can borrow/withdraw for a consenting user,
with outbound funds routed to the **owner** (not the caller) to eliminate router custody.

**Storage (1 mapping):**
```solidity
// owner => operator => approved
mapping(address => mapping(address => bool)) public positionOperator;
event PositionOperatorSet(address indexed owner, address indexed operator, bool approved);
```

**Function (1 setter, user-only, opt-in):**
```solidity
function setPositionOperator(address operator, bool approved) external {
    positionOperator[msg.sender][operator] = approved;
    emit PositionOperatorSet(msg.sender, operator, approved);
}
```

**Auth helper (internal view):**
```solidity
function _authorizedFor(StoredPosition storage p) internal view returns (bool) {
    return msg.sender == p.owner || positionOperator[p.owner][msg.sender];
}
```

**Require-site changes (exactly 2 gates flipped, + payout retargeting):**

1. `increaseDebt` 3-arg — `Cdp.sol:1215`: replace
   `if (!p.exists || p.owner != msg.sender)` with `if (!p.exists || !_authorizedFor(p))`.
   Retarget mint `Cdp.sol:1305`: `mintBorrow(msg.sender, amount)` → `mintBorrow(p.owner, amount)`.
2. `increaseDebt` 5-arg — `Cdp.sol:1368`: same gate swap.
   Retarget `Cdp.sol:1523`/`1531`: mint/transmute destination `msg.sender` → `p.owner`.
3. `withdraw` — `Cdp.sol:1105`: same gate swap.
   Retarget collateral egress `Cdp.sol:1161`/`1165`: `msg.sender` → `p.owner`.

`deposit` and `repay` need **no change** (already delegate-friendly).

**Why retarget payouts to `p.owner`:** it is **behavior-identical for direct users**
(`msg.sender == p.owner`), and for operator calls it sends funds straight to the owner — so the
router never holds user CDT or collateral (no custody window, no forwarding step, smaller attack
surface). Event emitters (`DebtIncreased`/`Withdraw` at `Cdp.sol:1309`,`1536`,`1168`) should also
log `p.owner` instead of `msg.sender` for correct indexing under operator calls (cosmetic).

**Effort:** ~1 mapping + 1 event + 1 setter + 1 helper + 2 gate edits + 3 payout retargets. No
storage-layout risk beyond appending one mapping (append at end of storage). This is an opt-in,
per-user consent primitive (mirrors ERC-721 `setApprovalForAll`), so it does not expand any
existing user's exposure unless they explicitly approve an operator.

**Parity note:** this is a **PORT-ONLY** addition (no Rust counterpart, like the founder vest).
Record it in the known-by-design notes so a parity audit does not flag it as drift.

---

## Security considerations

1. **Router custody window.** With the §5 payout-to-owner retargeting, the router never custodies
   CDT or collateral — Cdp sends directly to the owner. Only the transient collateral the router
   pulls from the user (via `transferFrom`/permit) before calling `cdp.deposit` sits in the router
   for the duration of one tx; it is immediately forwarded via `deposit(pull-from-router)`. Keep
   the router **stateless** (no idle balances) and add a sweep guard so any stuck dust can be
   recovered by anyone to the owner, not the router deployer.
2. **Approval-phishing surface.** `setPositionOperator` is a blanket, per-owner grant: an approved
   operator can borrow/withdraw for the user indefinitely until revoked. This is the same risk
   class as ERC-20 infinite-approve and ERC-721 `setApprovalForAll`. Mitigations: front-end shows
   the exact operator address; provide one-click revoke; consider (future) a scoped/expiring
   approval variant. The router contract itself should be immutable/verified and hold no admin
   keys that could redirect funds.
3. **Reentrancy.** Cdp guards each entrypoint with `nonReentrant` (per-call). The router makes
   plain sequential external calls, so no re-entrancy path exists as long as the router never
   invokes itself from a token/callback hook. Use ERC-2612 `permit` (no ERC-777/1363 callback
   surface) and standard `transferFrom`; avoid transfer hooks in the router path.
4. **Permit griefing.** A submitted `permit` can be front-run and consumed directly against the
   token, causing the router's own `permit` call to revert on a stale nonce. Wrap permit calls in
   `try/catch` and fall through to the allowance path so a front-run doesn't brick the whole flow.
5. **Solvency is still enforced by Cdp.** `increaseDebt`/`withdraw` run the full solvency +
   price-safety + supply-cap checks regardless of who calls them (`Cdp.sol:1184-1198`,
   `1240-1314`), so an operator cannot push a position insolvent. Delegation changes *who* calls,
   not *what* the invariants allow.

---

## Recommended sequencing

1. **Land W3 (ERC-2612 permit on MembraneToken)** first — the router's UX win depends on it.
2. **Decide on the §5 operator primitive** (see "single most important decision" below). It must
   land on the **WIP `Cdp.sol` on master**, not this worktree, and go through the normal Cdp
   review + parity known-by-design entry.
3. **Only after §5 is merged into Cdp**, build `CdpRouter.sol` + tests against the deploy fixture
   (`DeployFullSystem.s.sol`), covering: create+deposit+borrow atomic, repay+withdraw atomic,
   permit path + allowance fallback, operator-not-approved revert, and a no-stuck-balance sweep
   assertion. `forge build` + `forge test` green before merge.
4. Wire the router address into the frontend as a follow-up (analogous to W6).

**Single most important decision for the user:** whether to add the opt-in
`setPositionOperator` primitive (§5) to the WIP `Cdp.sol`. Everything else (permit, router code,
FE wiring) is downstream of that yes/no. If no, there is no atomic `depositAndBorrow` /
`repayAndWithdraw` for users and the frontend must keep prompting per-step, per-wallet.
