// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {IFiatTokenBlacklist} from "../interfaces/IFiatTokenBlacklist.sol";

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
    function balance(address token) external view returns (uint256);
    // -- migration (onlyCdp) — Phase B promote/demote --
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

/// @title  AssetFreezeList
/// @notice Per-ASSET capability probe for an issuer freeze list.
/// @dev    PORT NOTE: net-new, no Quint parity.
///
///         WHY A CAPABILITY CHECK: the isolation design exists because ANY
///         collateral asset may turn out to carry an issuer freeze, and which
///         one cannot be known ex ante. So the probe must be asked of the
///         asset, not assumed of USDC. An asset that does not implement the
///         surface reports NOT frozen — it must never revert, because the
///         probe sits on the liquidation path and a revert there bricks the
///         position permanently.
library AssetFreezeList {
    /// @notice True only when `asset` implements the freeze-list view AND
    ///         reports `account` frozen.
    /// @dev    Deliberately a raw `staticcall` rather than `try/catch`: a
    ///         `try` whose SUCCESS-path returndata fails to ABI-decode does
    ///         NOT fall into `catch`, it reverts the caller. A token with a
    ///         permissive fallback (returns 0 bytes) would therefore brick
    ///         liquidation under `try/catch`. Requiring exactly 32 bytes back
    ///         makes "no such method" indistinguishable from "not frozen",
    ///         which is the documented intent of the probe.
    ///
    ///         EXTENSION POINT: only Circle's `isBlacklisted(address)` shape
    ///         is recognised today. Other freeze-list ABIs (e.g. Tether's
    ///         `isBlackListed(address)`) are additional selectors probed here;
    ///         adding one is a capability change, so it is deliberately NOT
    ///         bundled into this refactor.
    function isFrozen(address asset, address account) internal view returns (bool) {
        if (asset == address(0) || account == address(0)) return false;
        (bool ok, bytes memory ret) =
            asset.staticcall(abi.encodeWithSelector(IFiatTokenBlacklist.isBlacklisted.selector, account));
        if (!ok || ret.length != 32) return false;
        return abi.decode(ret, (bool));
    }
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
///         — the CDP owns that mapping, and `Collateral`'s free-list re-issues
///         drained clones (`sweepTo` + `isEmpty` below are the recycler's
///         hooks). This matters because EIP-6780 (Cancun) makes SELFDESTRUCT
///         unable to erase the code or storage of a contract created in an
///         earlier transaction, so drained clones are RECYCLED, never destroyed.
///
///         The implementation is deliberately MINIMAL and UNPATCHABLE: an
///         already-deployed clone cannot be upgraded, and the impl recorded by
///         `Collateral.wireCustody` is CREATE-ONCE, so what ships is what every
///         clone runs forever. Keep this contract small and heavily audited.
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
    /// @dev    The user must approve THIS clone, not the CDP. A frozen `from`
    ///         or clone makes the transfer revert and bubble up.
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

    /// @notice MIGRATION-IN (Phase B promote): the CDP has already raw-transferred
    ///         pooled funds of `token` INTO this clone; credit the balance delta
    ///         (`balanceOf − ledgerOf`) and register the token. No transferFrom —
    ///         the tokens arrived out-of-band, this only reconciles the ledger.
    /// @dev    Fee-on-transfer safe by construction: only the funds that actually
    ///         landed are credited, and a recycled clone whose ledger was zeroed
    ///         by {sweepTo} credits its full fresh balance. The loops that make
    ///         promote/demote work live HERE (and in {sweepTo}) rather than in the
    ///         byte-constrained CDP.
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

    /// @notice DEMOTE (Phase B): push every live token balance out to `to`, zero
    ///         each ledger, and ASSERT the clone is physically empty afterward.
    ///         Used when a position drops below the isolation floor and its
    ///         custody folds back into the shared pool.
    /// @dev    A frozen token would make its `safeTransfer` revert, so reaching
    ///         the post-condition guarantees the token moved. The CDP only calls
    ///         this on a NON-blacklisted clone (a frozen clone is left for the
    ///         auction path), so the assert is a defence-in-depth invariant, not
    ///         the primary guard.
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

    /// @notice True when the clone holds zero LIVE balance of every token it has
    ///         ever touched. The recycler's emptiness gate before re-issuing a
    ///         drained clone to a new position.
    /// @dev    `_tokens` is never pruned (first-touch order), so a recycled clone
    ///         still lists past denoms — but each reads back a zero live balance
    ///         after {sweepTo}, so this returns true.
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
