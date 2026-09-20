// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {AssetFreezeList} from "./AssetFreezeList.sol";
import {SeizureTransfer} from "./SeizureTransfer.sol";

/// @title  IPositionCustody
/// @notice Interface the CDP (attached mode) and the auction winner / protocol
///         (detached mode) use to talk to a per-position custody clone.
/// @dev    PORT NOTE: net-new, no Quint parity.
///
///         SHAPE: ONE clone per POSITION, holding MANY tokens — not one clone
///         per (position, token). Every entrypoint that moves value therefore
///         carries an explicit `token`; the clone itself is denom-agnostic.
interface IPositionCustody {
    // -- attached mode (onlyCdp) --
    function initialize(address cdp_) external;
    function pullIn(address token, address from, uint256 amount) external returns (uint256 credited);
    function pushOut(address token, address to, uint256 amount) external returns (uint256 sent);
    function seize(address token, address to, uint256 amount) external returns (uint256 sent, bool frozen);
    function balance(address token) external view returns (uint256);
    function probeSelfFrozen(address token) external returns (bool frozen);
    // -- migration (onlyCdp) — the CUSTODY_VALUE_FLOOR promote/demote pair --
    function syncIn(address token) external returns (uint256 credited);
    function sweepTo(address to) external;
    function isEmpty() external view returns (bool);
    // -- hand-off (onlyCdp) --
    function detach(address newOwner) external;
    // -- detached mode (onlyOwner = the auction winner or the protocol) --
    function claim(address token, address to, uint256 amount) external returns (uint256 sent);
    // -- views --
    function cdp() external view returns (address);
    function owner() external view returns (address);
    function detached() external view returns (bool);
    function ledgerOf(address token) external view returns (uint256);
    function tokens() external view returns (address[] memory);
    function tokenCount() external view returns (uint256);
}

/// @title  PositionCustody
/// @notice Per-POSITION multi-token vault deployed as an EIP-1167 minimal-proxy
///         clone (OpenZeppelin `Clones`). A CDP position that deposits a
///         custodied denom gets its own clone, so an issuer freeze on any one
///         asset freezes only that one position's funds instead of the whole
///         pooled CDP balance.
/// @dev    PORT NOTE: net-new, no Quint parity. Generalizes the former
///         `UsdcCustody`, which could only ever hold one hardcoded token.
///         Mirrors the safety conventions of `interfaces/IDeployableVenue.sol`:
///         a single trusted caller and balance-delta accounting (the caller
///         never trusts a self-reported amount).
///
///         ONE CONTRACT, MANY TOKENS — the censorship rationale: any collateral
///         asset may carry an issuer freeze and you cannot know which ex ante,
///         so every user's collateral must sit at an address no other user
///         shares. That is satisfied by one clone per position; splitting per
///         (position, token) would multiply deployments for no extra isolation.
///
///         LIFECYCLE — two modes:
///         - ATTACHED (default): the CDP is the sole controller. It routes
///           deposits (`pullIn`) and withdrawals (`pushOut`) tied to the
///           position. `onlyCdp`-gated.
///         - DETACHED (post blacklist-auction settlement or bad-debt route):
///           ownership is handed to the auction winner (or the protocol
///           treasury when the frozen asset could not be sold). The owner
///           claims DIRECTLY from this clone via `claim` — NOT through the
///           CDP. The CDP can no longer move the funds. `tokens()` lets the
///           new owner enumerate what it inherited.
///
///         The clone cannot run a constructor (EIP-1167 delegatecalls the
///         implementation's runtime code, so constructor logic never executes
///         in the clone's context) — state is set once via `initialize`.
///
///         RECYCLED (Phase B): no field binds a clone to one position for life
///         — the CDP owns that mapping, and `Collateral`'s free-list
///         (contracts/Collateral.sol `acquireClone`/`releaseClone`) re-issues
///         drained clones to new positions. {sweepTo} and {isEmpty} below are
///         the recycler's drain and emptiness hooks. This matters because
///         EIP-6780 (Cancun) makes SELFDESTRUCT unable to erase the code or
///         storage of a contract created in an earlier transaction, so drained
///         clones are RECYCLED, never destroyed — otherwise every closed
///         position would leak a permanently un-reclaimable contract.
///
///         The implementation is deliberately MINIMAL and UNPATCHABLE: an
///         already-deployed clone cannot be upgraded, and changing the CDP's
///         `usdcCustodyImpl` only affects clones minted afterwards. Keep this
///         contract small and heavily audited.
contract PositionCustody is IPositionCustody {
    using SafeERC20 for IERC20;

    /// @notice The only authorized controller while attached. Set once.
    address public cdp;
    /// @notice Owner of the funds once detached (auction winner / protocol).
    address public owner;
    /// @notice False while CDP-controlled; true once handed off via `detach`.
    bool public detached;

    bool private _initialized;

    /// @notice Per-token internal accounting: everything this clone has been
    ///         credited minus everything it has released, per ERC20.
    /// @dev    Deliberately SEPARATE from `balance(token)` (the live
    ///         `balanceOf`). The two diverge on a direct donation or on a
    ///         rebasing/fee-on-transfer quirk; `balance` remains the source of
    ///         truth for what can actually be moved, while this ledger is what
    ///         the clone was told to hold. Never used to gate a transfer.
    mapping(address => uint256) public ledgerOf;

    /// @notice Every token this clone has ever been credited, in first-touch
    ///         order. Bounded by the distinct denoms the position deposited.
    address[] private _tokens;
    mapping(address => bool) private _seen;

    error AlreadyInitialized();
    error NotCdp();
    error NotOwner();
    error AlreadyDetached();
    error NotDetached();
    error ZeroAddress();
    error SweepIncomplete(address token);

    event Initialized(address indexed cdp);
    event Detached(address indexed newOwner);
    event PulledIn(address indexed token, address indexed from, uint256 credited);
    event PushedOut(address indexed token, address indexed to, uint256 sent);
    event Claimed(address indexed token, address indexed to, uint256 sent);
    event SeizeFrozen(address indexed token, address indexed to, uint256 amount);

    /// @notice Attached-mode gate: only the CDP, and only before hand-off.
    modifier onlyCdp() {
        if (msg.sender != cdp) revert NotCdp();
        if (detached) revert AlreadyDetached();
        _;
    }

    /// @notice Detached-mode gate: only the owner, and only after hand-off.
    modifier onlyOwner() {
        if (!detached) revert NotDetached();
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    /// @notice One-time init, called by the CDP immediately after `Clones.clone`.
    /// @dev    No token argument — the clone is denom-agnostic and learns which
    ///         ERC20s it holds from the `pullIn` calls the CDP makes.
    function initialize(address cdp_) external {
        if (_initialized) revert AlreadyInitialized();
        if (cdp_ == address(0)) revert ZeroAddress();
        cdp = cdp_;
        _initialized = true;
        emit Initialized(cdp_);
    }

    /// @notice Pull `amount` of `token` from `from` into this clone. Returns the
    ///         balance-delta actually received (not the nominal `amount`).
    /// @dev    The caller of this function must have approved THIS clone, not
    ///         the CDP.
    ///
    ///         NO LONGER CALLED BY `Cdp` (owner ruling 2026-09-19). `deposit`
    ///         used to route an already-isolated position's funds through here,
    ///         which forced depositors to approve a PER-POSITION address they
    ///         could only discover after the position existed. Deposits now
    ///         always pull to the CDP under the ordinary `approve(cdp)` flow
    ///         and reach this clone via {syncIn}. Kept as part of the clone's
    ///         published surface, but DO NOT re-wire `Cdp.deposit` to it — the
    ///         approval break is the reason custody registration was deferred
    ///         in the first place (commit 74b0c183).
    ///
    ///         A frozen `from` or clone makes the transfer revert and bubble up.
    function pullIn(address token, address from, uint256 amount) external onlyCdp returns (uint256 credited) {
        if (token == address(0)) revert ZeroAddress();
        if (amount == 0) return 0;
        IERC20 t = IERC20(token);
        uint256 balBefore = t.balanceOf(address(this));
        t.safeTransferFrom(from, address(this), amount);
        credited = t.balanceOf(address(this)) - balBefore;
        if (!_seen[token]) {
            _seen[token] = true;
            _tokens.push(token);
        }
        ledgerOf[token] += credited;
        emit PulledIn(token, from, credited);
    }

    /// @notice Push `amount` of `token` from this clone to `to` (attached mode).
    ///         Returns the balance-delta actually sent.
    /// @dev    Reverts if the clone or `to` is frozen by the issuer — that is
    ///         exactly the per-position freeze isolation this design provides.
    function pushOut(address token, address to, uint256 amount) external onlyCdp returns (uint256 sent) {
        if (token == address(0)) revert ZeroAddress();
        if (amount == 0) return 0;
        IERC20 t = IERC20(token);
        uint256 balBefore = t.balanceOf(address(this));
        t.safeTransfer(to, amount);
        sent = balBefore - t.balanceOf(address(this));
        ledgerOf[token] = ledgerOf[token] > sent ? ledgerOf[token] - sent : 0;
        emit PushedOut(token, to, sent);
    }

    /// @notice LIQUIDATION-SEIZURE variant of {pushOut}: instead of reverting
    ///         when the issuer has frozen this clone, classifies the failure
    ///         and returns `frozen = true` so the CDP can mark the asset
    ///         unseizable for this position and CONTINUE the cascade. All
    ///         non-freeze failures (recipient blacklisted, gas floor breach)
    ///         still revert — see {SeizureTransfer} for the guard stack.
    /// @dev    `onlyCdp`, and the CDP only calls this from its
    ///         engine-gated seizure paths (`pullFee`/`sellCollateralViaWall`),
    ///         so a frozen verdict can only originate inside a real
    ///         liquidation of a real position. User-facing withdrawals keep
    ///         using {pushOut}, where a loud revert is the correct behavior.
    function seize(address token, address to, uint256 amount) external onlyCdp returns (uint256 sent, bool frozen) {
        if (token == address(0)) revert ZeroAddress();
        if (amount == 0) return (0, false);
        (sent, frozen) = SeizureTransfer.attempt(IERC20(token), to, amount);
        if (frozen) {
            emit SeizeFrozen(token, to, amount);
            return (0, true);
        }
        ledgerOf[token] = ledgerOf[token] > sent ? ledgerOf[token] - sent : 0;
        emit PushedOut(token, to, sent);
    }

    /// @notice Ask the issuer, from THIS clone's own address, whether it may
    ///         still move `token`. Seizes nothing and sends nothing anywhere:
    ///         the only destination {SeizureTransfer.probeSelf} can use is this
    ///         contract, and it moves 1 wei to itself.
    /// @dev    The freeze is a property of the HOLDER, so the probe has to
    ///         execute in the holder's context — the CDP cannot ask on the
    ///         clone's behalf. `onlyCdp` keeps the entrypoint behind
    ///         `Cdp.probeFrozen`, which is where the position/denom validation
    ///         and the `observedFrozen` write live; the clone itself stays a
    ///         dumb vault with no policy in it.
    function probeSelfFrozen(address token) external onlyCdp returns (bool frozen) {
        if (token == address(0)) revert ZeroAddress();
        frozen = SeizureTransfer.probeSelf(IERC20(token));
        if (frozen) emit SeizeFrozen(token, address(this), 0);
    }

    /// @notice MIGRATION-IN (PROMOTE across `CUSTODY_VALUE_FLOOR`): the CDP has
    ///         ALREADY raw-transferred pooled funds of `token` into this clone;
    ///         credit the balance delta (`balanceOf − ledgerOf`) and register the
    ///         token. Deliberately NOT a `transferFrom` — the tokens arrived
    ///         out-of-band from the CDP's own shared pool, where no allowance
    ///         exists and none should be required; this only reconciles the
    ///         ledger to physical reality.
    /// @dev    Fee-on-transfer safe by construction: only what actually LANDED is
    ///         credited, so a token that skims on transfer can never inflate this
    ///         clone's ledger above its real balance (which would later make
    ///         {sweepTo}'s post-condition unreachable). A RECYCLED clone whose
    ///         ledger was zeroed by {sweepTo} credits its full fresh balance,
    ///         because `ledgerOf == 0` makes the delta the whole balance.
    ///
    ///         Returns 0 (and registers nothing) when the balance did not grow,
    ///         so a stray double-call is a no-op rather than a double-credit.
    ///
    ///         The migration LOOPS live here and in {sweepTo} rather than in the
    ///         CDP on purpose: `Cdp` is already far over EIP-170, and this
    ///         implementation has room.
    function syncIn(address token) external onlyCdp returns (uint256 credited) {
        if (token == address(0)) revert ZeroAddress();
        uint256 bal = IERC20(token).balanceOf(address(this));
        uint256 led = ledgerOf[token];
        credited = bal > led ? bal - led : 0;
        if (credited == 0) return 0;
        if (!_seen[token]) {
            _seen[token] = true;
            _tokens.push(token);
        }
        ledgerOf[token] += credited;
        emit PulledIn(token, msg.sender, credited);
    }

    /// @notice DEMOTE below `CUSTODY_VALUE_FLOOR`: push every live token balance
    ///         out to `to` (the CDP's shared pool), zero each ledger, and ASSERT
    ///         the clone is physically empty afterward. Used when a position
    ///         falls under the isolation floor and its custody folds back into
    ///         the pool so the clone can be recycled.
    /// @dev    THE POST-CONDITION IS THE POINT: `releaseClone` puts this clone on
    ///         a free-list where a LATER, UNRELATED position may inherit it. If a
    ///         sweep silently left dust behind, that dust would become the next
    ///         position's phantom collateral — a cross-position fund leak. A
    ///         frozen token makes its own `safeTransfer` revert, so reaching the
    ///         check already proves the token moved; `SweepIncomplete` catches the
    ///         residual case a plain revert cannot (a token that returns success
    ///         while transferring less than asked).
    ///
    ///         The CDP only calls this on a NON-frozen clone — `_reconcileCustody`
    ///         skips the demote entirely when the clone is blacklisted for any
    ///         custodied denom, leaving it for the blacklist-auction path — so
    ///         this assert is defence-in-depth, not the primary guard.
    function sweepTo(address to) external onlyCdp {
        if (to == address(0)) revert ZeroAddress();
        uint256 n = _tokens.length;
        for (uint256 i = 0; i < n; ++i) {
            address token = _tokens[i];
            IERC20 t = IERC20(token);
            uint256 bal = t.balanceOf(address(this));
            if (bal > 0) t.safeTransfer(to, bal);
            ledgerOf[token] = 0;
            emit PushedOut(token, to, bal);
            if (t.balanceOf(address(this)) != 0) revert SweepIncomplete(token);
        }
    }

    /// @notice True when this clone holds zero LIVE balance of every token it has
    ///         ever touched. The recycler's emptiness gate before re-issuing a
    ///         drained clone to a new position.
    /// @dev    Reads `balanceOf`, NOT `ledgerOf`: a direct donation to a clone
    ///         sitting on the free-list moves the balance without touching the
    ///         ledger, and handing that donated balance to the next position
    ///         would be exactly the cross-position leak {sweepTo} guards against.
    ///         `_tokens` is never pruned (first-touch order), so a recycled clone
    ///         still lists past denoms — each simply reads back zero.
    function isEmpty() external view returns (bool) {
        uint256 n = _tokens.length;
        for (uint256 i = 0; i < n; ++i) {
            if (IERC20(_tokens[i]).balanceOf(address(this)) != 0) return false;
        }
        return true;
    }

    /// @notice Hand custody of the frozen funds to `newOwner` (auction winner
    ///         or protocol treasury) and flip to detached mode. The CDP loses
    ///         all further control over EVERY token in this clone. The tokens
    ///         never move here — the frozen one cannot — only the authority
    ///         over them does.
    function detach(address newOwner) external onlyCdp {
        if (newOwner == address(0)) revert ZeroAddress();
        owner = newOwner;
        detached = true;
        emit Detached(newOwner);
    }

    /// @notice Detached-mode withdrawal: the owner claims `amount` of `token`
    ///         to `to`. Reverts while the issuer still has the clone frozen —
    ///         the owner retries once it is un-frozen. Returns the
    ///         balance-delta actually sent.
    function claim(address token, address to, uint256 amount) external onlyOwner returns (uint256 sent) {
        if (token == address(0) || to == address(0)) revert ZeroAddress();
        if (amount == 0) return 0;
        IERC20 t = IERC20(token);
        uint256 balBefore = t.balanceOf(address(this));
        t.safeTransfer(to, amount);
        sent = balBefore - t.balanceOf(address(this));
        ledgerOf[token] = ledgerOf[token] > sent ? ledgerOf[token] - sent : 0;
        emit Claimed(token, to, sent);
    }

    /// @notice The clone's live balance of `token` — the CDP's source of truth
    ///         for reconciling against the position's recorded collateral.
    function balance(address token) external view returns (uint256) {
        return IERC20(token).balanceOf(address(this));
    }

    /// @notice Every token this clone has held, so a detached owner can
    ///         enumerate what it inherited without off-chain indexing.
    function tokens() external view returns (address[] memory) {
        return _tokens;
    }

    /// @notice Length of {tokens}, for paginated readers.
    function tokenCount() external view returns (uint256) {
        return _tokens.length;
    }
}
