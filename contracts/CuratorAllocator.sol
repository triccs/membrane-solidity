// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC4626} from "@openzeppelin/contracts/interfaces/IERC4626.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {ICuratorRegistry} from "./interfaces/ICuratorRegistry.sol";

/// @title  CuratorAllocator
/// @notice THE routing organ for curator-vault capital, and the SOLE writer of
///         the `CuratorRegistry` tracked-AUM ledger. PORT-ONLY (N4) — no Rust
///         analogue; registered as such, not waived.
///
///         WHY THIS EXISTS (T3 / R15, owner ruling). The ranking denominator
///         must not be authored by the thing it ranks. Two predecessors failed
///         that test:
///           1. `setAum(totalAssets())` — a LEVEL derived from
///              `IERC4626(venue).convertToAssets(...)` over curator-CHOSEN
///              venues. A venue that marks itself down drives the denominator
///              toward zero and buys the top of the redemption ladder for free
///              (the dTRINITY / Cream-yUSD / Resupply / Morpho PT-reUSD /
///              Makina primitive).
///           2. Vault-reported FLOWS (`vault.creditAum(assets)`) — better,
///              because a mark can no longer reach the number, but still the
///              measured subject asserting its own measurement. Any vault
///              bytecode that ever ships with a reporting bug, or any future
///              template with a looser deposit path, writes the ledger.
///
///         THE PROPERTY: the ORGAN THAT MOVES THE CAPITAL WRITES THE LEDGER, in
///         the same transaction the value moves. `allocate` credits only after
///         it has actually pulled the ERC-20 and deposited it; `unwind` debits
///         only after it has actually redeemed. There is no path by which the
///         registry's AUM changes without this contract having moved money.
///
///         PRECEDENT: `Transmuter.drawnOf` (contracts/Transmuter.sol:1959) —
///         the Transmuter, not the vault, records what the vault drew, on the
///         same line that performs the draw. This contract is that shape
///         applied to the curator layer.
///
///         CONTAINMENT (deliberate, state it plainly): a direct EOA `deposit()`
///         into a curator vault earns that vault ZERO tracked AUM and therefore
///         zero ranking credit. Tracked AUM is a claim about PROTOCOL-ROUTED
///         capital, not about vault size. A curator who wants ranking credit
///         must take capital routed through here. The error direction is safe:
///         un-routed capital under-states the denominator, and with no routed
///         capital `realizedRate` returns 0 (the R15 inversion) — bucket 0,
///         redeemed FIRST. Unmeasured capital gets the worst rung, never the
///         best.
///
///         CUSTODY IS FORCED, NOT CHOSEN. `CuratorVault` shares are
///         non-transferable (`CuratorVault._update` reverts on any
///         non-mint/burn transfer, contracts/vaults/CuratorVault.sol:371-374),
///         so this contract cannot mint shares to a minter and cannot receive
///         them afterwards. It therefore HOLDS the shares itself and keeps its
///         own per-minter claim ledger (`shareOf` / `principalOf`). The same
///         constraint forces it to be both caller and receiver on the vault's
///         money paths: `CuratorVault._deposit` requires `receiver == caller`
///         and `_withdraw` requires `receiver == owner_ == caller`.
///
///         TRUST BOUNDARY, honestly: `shareOf` is this contract's own book.
///         A minter's claim is only as good as this contract's bytecode. That
///         is a smaller boundary than "trust the vault's self-report", not no
///         boundary. There is no admin here at all — no owner, no setters, no
///         upgrade hook, no rescue path — so the book cannot be rewritten.
///
///         NAMING: unrelated to `CuratorVault.isAllocator`, which is the
///         MetaMorpho-style in-vault REALLOCATION role. This is a protocol
///         organ that routes capital INTO vaults.
contract CuratorAllocator is ReentrancyGuard {
    using SafeERC20 for IERC20;

    // =================================================================
    // Immutable wiring
    // =================================================================

    /// @notice The registry whose tracked-AUM ledger this organ writes.
    ///         Immutable: a settable registry would be a back door into the
    ///         ledger, since the registry authorizes on `msg.sender == this`.
    ICuratorRegistry public immutable registry;

    // =================================================================
    // Per-minter claim book (this contract holds the shares)
    // =================================================================

    /// @notice Vault shares this contract holds ON BEHALF OF a minter.
    ///         `shareOf[minter][vault]`.
    mapping(address => mapping(address => uint256)) public shareOf;

    /// @notice PRINCIPAL a minter routed into a vault and has not yet routed
    ///         out. `principalOf[minter][vault]`. This — not marked value — is
    ///         what the registry ledger mirrors.
    mapping(address => mapping(address => uint256)) public principalOf;

    /// @notice Σ `shareOf[*][vault]` — every share this contract holds in
    ///         `vault`. Equals `IERC4626(vault).balanceOf(address(this))` unless
    ///         someone force-sends shares (which non-transferable shares make
    ///         impossible for `CuratorVault`).
    mapping(address => uint256) public totalShareOf;

    // =================================================================
    // Errors (custom, house style — no string reverts)
    // =================================================================

    error ZeroAddress();
    error ZeroAmount();
    error VaultNotListed(address vault);
    error InsufficientShares(address vault, uint256 held, uint256 requested);
    /// @notice A deposit that mints no shares would credit principal the minter
    ///         could never unwind — a donation, not an allocation. Reverted.
    error ZeroSharesMinted(address vault, uint256 amount);

    // =================================================================
    // Events
    // =================================================================

    /// @notice Capital routed IN. `amount` is what actually landed here (the
    ///         measured delta), which is also what was credited to the ledger.
    event Allocated(
        address indexed minter, address indexed vault, uint256 amount, uint256 shares
    );

    /// @notice Capital routed OUT. `assets` is what the minter received;
    ///         `principalDebited` is what left the registry ledger. They differ
    ///         by venue P&L — see `unwind`.
    event Unwound(
        address indexed minter,
        address indexed vault,
        uint256 shares,
        uint256 assets,
        uint256 principalDebited
    );

    // =================================================================
    // Constructor
    // =================================================================

    /// @param registry_ The CuratorRegistry. Must already be deployed; the
    ///        registry is then wired the other way at ITS `initialize`
    ///        (`curatorAllocator_`), which is what authorizes this contract to
    ///        write the ledger. Deploy order: registry → allocator → initialize.
    constructor(ICuratorRegistry registry_) {
        if (address(registry_) == address(0)) revert ZeroAddress();
        registry = registry_;
    }

    // =================================================================
    // Route capital IN
    // =================================================================

    /// @notice Route `amount` of `vault`'s deposit asset from the caller into
    ///         `vault`, and credit the registry ledger in the same transaction.
    /// @param  vault  A LISTED curator vault (ERC-4626).
    /// @param  amount Deposit-asset amount to pull from `msg.sender`.
    /// @return shares Vault shares minted to this contract and booked to the
    ///         caller's claim.
    ///
    /// @dev MEASUREMENT CHOICES (stated explicitly, both directions matter):
    ///      - The ROUTED AMOUNT is measured as a BALANCE DELTA across the pull,
    ///        not taken from the `amount` argument. On a fee-on-transfer or
    ///        rebasing asset the argument over-states what arrived, and
    ///        crediting an amount that never landed would inflate the ranking
    ///        denominator with capital the protocol does not hold. The delta is
    ///        the only number backed by a balance.
    ///      - SHARES are taken from `deposit`'s RETURN VALUE. ERC-4626 defines
    ///        it as the shares minted for exactly this call; re-deriving it from
    ///        a `balanceOf` delta would be identical for a correct vault and
    ///        strictly more fragile (it double-counts any concurrent credit).
    ///        The vault's own deposit rounding (shares floor — against the
    ///        depositor) therefore lands on this contract, i.e. on the routing
    ///        minter, which is the correct side.
    ///
    ///      The vault is deposited to `address(this)` because
    ///      `CuratorVault._deposit` reverts `ReceiverMustBeSender` unless
    ///      `receiver == caller`; combined with non-transferable shares, this
    ///      organ must be both.
    function allocate(address vault, uint256 amount)
        external
        nonReentrant
        returns (uint256 shares)
    {
        if (amount == 0) revert ZeroAmount();
        if (!registry.isListed(vault)) revert VaultNotListed(vault);

        IERC20 assetToken = IERC20(IERC4626(vault).asset());

        uint256 preAsset = assetToken.balanceOf(address(this));
        assetToken.safeTransferFrom(msg.sender, address(this), amount);
        uint256 received = assetToken.balanceOf(address(this)) - preAsset;
        if (received == 0) revert ZeroAmount();

        assetToken.forceApprove(vault, received);
        shares = IERC4626(vault).deposit(received, address(this));
        // Zero the allowance rather than trusting the vault to have spent it
        // exactly (the same discipline as CuratorVault's transmute hand-off).
        assetToken.forceApprove(vault, 0);

        if (shares == 0) revert ZeroSharesMinted(vault, received);

        shareOf[msg.sender][vault] += shares;
        totalShareOf[vault] += shares;
        principalOf[msg.sender][vault] += received;

        // Ledger stamped in the SAME transaction the value moved — the organ
        // property. Reverts unless this contract is the registry's wired
        // `curatorAllocator`.
        registry.creditAum(vault, received);

        emit Allocated(msg.sender, vault, received, shares);
    }

    // =================================================================
    // Route capital OUT
    // =================================================================

    /// @notice Redeem `shares` of the caller's claim on `vault`, debit the
    ///         caller's routed principal pro-rata, and forward the proceeds.
    /// @param  vault  The vault to unwind from.
    /// @param  shares Shares of the CALLER'S claim to burn.
    /// @return assets Deposit-asset amount forwarded to the caller.
    ///
    /// @dev WHY THE LEDGER IS DEBITED BY PRINCIPAL, NEVER BY `assets`.
    ///      `assets` is the MARKED exit value: it includes venue yield and can
    ///      exceed the principal that was routed in. The registry ledger tracks
    ///      routed PRINCIPAL, so debiting `assets` would let a PROFITABLE exit
    ///      subtract more than was ever added and drive `trackedAum` below the
    ///      capital actually routed — the R15 direction exactly, re-entered
    ///      from the credit side instead of the mark side. Worse, it would put
    ///      a venue mark back on the rate path through the redeem quote, which
    ///      is the one thing T3 exists to prevent. So: `assets` goes to the
    ///      minter, `principalDebited` goes to the ledger, and the two are
    ///      allowed to differ by exactly the vault's P&L.
    ///
    ///      PRO-RATA, and its rounding direction. The debit is
    ///      `principal × shares / held` over the CALLER'S own book, floored
    ///      (`Math.mulDiv` truncates). A partial unwind therefore debits at most
    ///      the true share and usually a wei less, leaving `trackedAum` very
    ///      slightly OVER-stated. That is the safe direction: a larger
    ///      denominator LOWERS `realizedRate`, which moves the vault toward
    ///      being redeemed EARLIER — every rounding error lands on the vault's
    ///      cost side, the same discipline as the CS-1 coverage `min()`. There
    ///      is deliberately NO full-exit special case — see R22 in the body.
    ///
    ///      MEASUREMENT: `assets` is the BALANCE DELTA across the redeem, not
    ///      `redeem`'s return value. This contract forwards the proceeds, and
    ///      forwarding a computed number larger than what actually arrived would
    ///      either revert or pay one minter out of another's position. The delta
    ///      is the only number backed by a balance. (Contrast `allocate`, where
    ///      shares are unforwardable and the return value is the right source.)
    ///
    ///      `redeem(shares, address(this), address(this))` because
    ///      `CuratorVault._withdraw` requires `receiver == owner_ == caller`.
    function unwind(address vault, uint256 shares)
        external
        nonReentrant
        returns (uint256 assets)
    {
        if (shares == 0) revert ZeroAmount();

        uint256 held = shareOf[msg.sender][vault];
        if (held < shares) revert InsufficientShares(vault, held, shares);

        uint256 principal = principalOf[msg.sender][vault];
        // Share-proportional measure. NOT trustworthy alone — see the `min`
        // below (R22).
        uint256 proRata = shares == held ? principal : Math.mulDiv(principal, shares, held);

        // Effects on the SHARE book BEFORE any external call, so a reentrant
        // `unwind` cannot spend the same shares twice. The principal leg settles
        // after the redeem because it depends on the assets that actually
        // arrived; `nonReentrant` covers the gap.
        shareOf[msg.sender][vault] = held - shares;
        totalShareOf[vault] -= shares;

        IERC20 assetToken = IERC20(IERC4626(vault).asset());
        uint256 preAsset = assetToken.balanceOf(address(this));
        IERC4626(vault).redeem(shares, address(this), address(this));
        assets = assetToken.balanceOf(address(this)) - preAsset;

        // R22 — TWO INDEPENDENT MEASURES, TAKE THE min().
        //
        // `proRata` alone is EXPLOITABLE. `principalOf` is a single AVERAGED
        // scalar and the ratio divides by `held` — but the shares an allocation
        // buys are `amount / sharePrice`, and share price IS the curator-chosen
        // venue mark. Mark the venue down, allocate dust (which now buys a huge
        // share count at the depressed price), unwind exactly those shares, and
        // the average debits far more principal than the dust cost. Measured in
        // `test/regression/R22AllocatorCostBasis.t.sol`: twelve cycles drained a
        // 1,000,000e18 ledger to ~12,001e18 while the capital never left the
        // vault. That is R15 reborn — through share price instead of through
        // `totalAssets()`.
        //
        // `assets` is the balance delta of tokens that ACTUALLY arrived. A fake
        // mark-down shrinks it too, and a fake mark-up cannot conjure tokens the
        // vault does not hold, so it is mark-resistant in BOTH directions. Alone
        // it would over-debit a profitable partial exit, since proceeds include
        // yield and yield is not a return of principal.
        //
        // The two are wrong in opposite directions, so `min` is right in both:
        // it can only UNDER-debit, leaving `trackedAum` over-stated, which
        // RAISES the denominator, LOWERS `realizedRate`, and moves the vault
        // toward being redeemed EARLIER. Every measurement error lands on the
        // vault's own cost side — the CS-1 coverage `min()` discipline. A full
        // exit still clears the remainder exactly, so an under-debit cannot
        // accumulate as permanent phantom AUM.
        // NO FULL-EXIT SPECIAL CASE. An earlier cut cleared the whole remaining
        // principal when `shares == held`, to stop floor-dust stranding as
        // phantom AUM. Fuzzing killed it: mark the venue down, then fully exit,
        // and the ledger zeroes while the real tokens stay in the vault — then
        // re-allocate dust to reclaim them against a ~0 ledger. The tension is
        // real but one-sided: leaving principal on the books OVER-states
        // `trackedAum` (safe — bigger denominator, lower rate, redeemed
        // earlier), whereas clearing it UNDER-states (directly exploitable for
        // ladder position). A permanent over-statement after a genuine venue
        // loss is exactly the miscount the owner ruled ACCEPTED for shortfalls.
        uint256 principalDebited = Math.min(assets, proRata);
        principalOf[msg.sender][vault] = principal - principalDebited;

        // Zero is tolerated (never reverted): a vault that lost everything must
        // still let its minters exit. The registry rejects a zero flow, so the
        // debit is skipped in the degenerate case where the pro-rata floors to
        // nothing — the residue is then debited by the eventual full unwind.
        if (principalDebited != 0) {
            registry.debitAum(vault, principalDebited);
        }

        if (assets != 0) {
            assetToken.safeTransfer(msg.sender, assets);
        }

        emit Unwound(msg.sender, vault, shares, assets, principalDebited);
    }
}
