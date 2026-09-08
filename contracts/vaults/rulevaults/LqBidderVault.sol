// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ERC4626} from "@openzeppelin/contracts/token/ERC20/extensions/ERC4626.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuardTransient} from
    "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

/// @dev Minimal read/write seam to the FROZEN `contracts/Transmuter.sol`. The
///      wrapper IS the depositing tranche user (HP-49): it enters/exits a
///      tranche on its own behalf and elects LQ premium tiers on its own stake.
///      `WithdrawAs` mirrors `Transmuter.WithdrawAs` (PROPORTIONAL, CDT, PAIRED)
///      by ABI position (uint8).
interface ITransmuterTranche {
    enum WithdrawAs {
        PROPORTIONAL,
        CDT,
        PAIRED
    }

    function enterVault(
        address recipient,
        uint256 fundsCdt,
        uint256 fundsPaired,
        bytes32[] calldata trancheAssets,
        bool[] calldata trancheJunior,
        uint256[] calldata trancheAmounts,
        bytes32 affiliate
    ) external;

    function exitVault(
        address effectiveUser,
        address recipient,
        bytes32[] calldata trancheAssets,
        bool[] calldata trancheJunior,
        uint256[] calldata vtAmounts,
        WithdrawAs withdrawAs
    ) external;

    // HP-50: the queue asset is decoupled from the tranche asset. This vault is
    // a single-tranche wrapper, so it elects on the queue of its OWN tranche
    // asset (`trancheAsset == queueAsset`); the cross-asset freedom is available
    // to direct callers of `Transmuter.toggleLqBid`.
    function toggleLqBid(bytes32 trancheAsset, bool junior, bytes32 queueAsset, uint256 tier, uint256 amount)
        external;
    function untoggleLqBid(bytes32 trancheAsset, bool junior, bytes32 queueAsset, uint256 tier, uint256 amount)
        external;

    function userTranches(address user, bytes32 asset, bool junior) external view returns (uint256);
    function trancheStates(bytes32 asset, bool junior)
        external
        view
        returns (uint256 vault_token_supply, uint256 total_staked);
    function lqElected(address user, bytes32 trancheAsset, bool junior, bytes32 queueAsset, uint256 tier)
        external
        view
        returns (uint256);
    function lqRegistry() external view returns (address);
    /// @dev Needed by `redeemAsComposition`: an exit may settle in this leg
    ///      when the pool's escrow-free CDT cannot cover the stake. Zero when
    ///      the Transmuter was deployed with swaps disabled.
    function pairedAsset() external view returns (address);
}

/// @dev Minimal seam to the FROZEN `contracts/CuratorRegistry.sol`. The vault
///      is a listed curator vault; it pushes its own payments/AUM/declared rate
///      (all `msg.sender == vault`-gated on the registry). `list()` is called
///      permissionlessly at deploy once the vault is factory-recognized.
/// @dev Minimal seam to the FROZEN `contracts/LiqQueue.sol`. Read-only here:
///      the vault must know the queue's `maxPremium` so it never elects a tier
///      the queue would reject.
interface ILiqQueueView {
    struct Queue {
        bytes32 bidForDenom;
        uint256 maxPremium;
        uint256 currentBidId;
        uint256 bidThreshold;
        bool exists;
    }

    /// @dev `LiqQueue.queues` is INTERNAL; `getQueue` is the public accessor.
    function getQueue(bytes32 asset) external view returns (Queue memory);
    /// @dev One collateral token per queue asset, set once in `addQueue`.
    function collateralToken(bytes32 asset) external view returns (address);
    /// @dev HP-50/M1-LQ-1: an EMPTY `bidIds` array claims the caller's whole
    ///      drained aggregate (incl. registry legs). Reverts when nothing owed.
    function claimLiquidations(bytes32 asset, uint256[] calldata bidIds) external returns (uint256 total);
    // ---- read surface for `pendingCollateralValue` (NAV-dip fix): the
    //      vault's unclaimed winnings, all view-safe and O(1) each ----
    /// @dev Drained-slot aggregate (public mapping, LiqQueue.sol).
    function claimableCollateral(bytes32 asset, address user) external view returns (uint256);
    /// @dev The vault's live VIRT leg at `(asset, premium)`; (0,0) = none.
    function virtualBidOf(bytes32 asset, uint256 premium, address depositor, bool junior, bytes32 trancheAsset)
        external
        view
        returns (uint256 bidId, uint256 amount);
    /// @dev Accrued-but-unclaimed collateral of one bid, computed on read
    ///      (falls through to the registry's `legPending` for leg ids).
    function pendingCollateral(bytes32 asset, uint256 bidId) external view returns (uint256);
    /// @dev The QUEUE's leg registry (SET-ONCE via `setLqBackstop`). The leg
    ///      reads below are gated on THIS being wired — `virtualBidOf`
    ///      staticcalls it, and a queue with no registry would return empty
    ///      returndata that reverts the decode in our frame.
    function lqRegistry() external view returns (address);
}

/// @dev Minimal read seam to `contracts/LqProfileRegistry.sol`: the
///      closed-leg claim aggregate (public mapping). Address discovered via
///      `transmuter.lqRegistry()` at read time — it is a SET-ONCE sink there.
interface ILqRegistryViewLite {
    function legClaimable(bytes32 asset, address user) external view returns (uint256);
}

/// @dev Minimal seam to `contracts/UniswapV3SellWallRouter.sol` — the two
///      PERMISSIONLESS surfaces added for rule vaults: an oracle quote and the
///      pull-based, oracle-floored collateral→CDT sale. Both revert when the
///      oracle is unsafe, which this vault treats as "no information" — no
///      sale happens and no state moves.
interface ISellRouterLite {
    function expectedCdtFor(address tokenIn, uint256 amountIn) external view returns (uint256);
    function sellToCdtFrom(address tokenIn, uint256 amountIn, uint256 minCdtOut) external returns (uint256);
}

/// @dev `creditAum` / `debitAum` were REMOVED from this seam: the tracked-AUM
///      ledger is organ-written by `CuratorAllocator`, and the registry now
///      rejects any caller that is not that organ. This vault reports nothing.
interface ICuratorRegistryLite {
    function isListed(address vault) external view returns (bool);
    function declareRate(address vault, uint256 rateWad) external;
}

/// @title  LqBidderVault  (W7 Template 2 — tranche/LQ auto-compounder)
/// @notice A zero-discretion ERC-4626 vault (asset = CDT) that pools depositor
///         CDT, deposits it into ONE transmuter tranche, and elects LQ premium
///         tiers BY RULE on its own stake. It GENERALIZES the HP-49 LQ-bidder
///         model — "the wrapper IS the depositing user" — riding the FROZEN
///         `Transmuter` unchanged (HP-58(2)/HP-59, §A12). PORT-ONLY (N4).
///
///         ── NAV / SHARE-RATE ──
///         The vault holds a tranche position: `userTranches` shares valued at
///         the tranche SHARE RATE (`total_staked / vault_token_supply`), so
///         `totalAssets() = idle CDT + (shares × total_staked / vault_token_supply)`.
///
///         CORRECTION (supersedes the original F2 "aggregate model" note, which
///         was WRONG and is kept described here so it is not reintroduced): that
///         note claimed the Transmuter converts won collateral and `addRevenue`s
///         CDT into the tranche, making NAV appreciation automatic. It does not.
///         `Transmuter.toggleLqBid` is explicit — "the collateral it wins is
///         YOURS, claimed with the normal `LiqQueue.claimLiquidations`. The
///         tranche earns nothing from it", and `LiqQueue` repeats it: "Won
///         collateral belongs to the DEPOSITOR … there is no recycle."
///         `addRevenue` is a generic "pull CDT from `msg.sender`" entrypoint
///         that no liquidation path calls.
///
///         So liquidation winnings are PER-BIDDER COLLATERAL CLAIMS, not tranche
///         yield. A fill DEBITS this vault's position (CDT is drawn off it) and
///         credits a collateral claim owned by this vault's address. Converting
///         that claim back into CDT and compounding it is THIS VAULT'S job — the
///         Transmuter must never see collateral. Until that crank exists, a fill
///         is a realized loss to depositors; see the pending compound work.
///
///         ── ZERO DISCRETION (HP-55) ──
///         The tranche `(asset, junior)`, the tier ladder and all wiring are
///         IMMUTABLE at construction. There is NO owner/guardian and NO setter.
///         The only mutating entrypoints are the standard 4626
///         `deposit`/`withdraw`, `redeemAsComposition`, and the PERMISSIONLESS
///         cranks (`elect`, `syncDeclaredRate`).
///
///         NO PROTOCOL FEE. LQ bidders do not pay the protocol — deployment
///         venues do — and the venue is a separate wrapper holding a position
///         in this vault.
contract LqBidderVault is ERC4626, ReentrancyGuardTransient {
    using SafeERC20 for IERC20;
    using Math for uint256;

    uint256 internal constant WAD = 1e18;
    /// @dev Mirror of `LiqQueue.MIN_PREMIUM` (integer percent). The upper bound
    ///      is the queue's own per-asset `maxPremium`, read live at
    ///      construction — see the ladder check in the constructor.
    uint256 internal constant MIN_PREMIUM = 1;
    /// @dev Minimum oracle value (CDT-wad) of a lot before `kickAuction` will
    ///      open an auction. A donated wei must not be able to spin the
    ///      auction machinery (kick → 1h..3d escrow → in-kind eligibility);
    ///      CDT is fixed at 18 decimals protocol-wide, so an absolute constant
    ///      (0.001 CDT) is dust to any real claim and enormous to any grief.
    uint256 internal constant MIN_KICK_VALUE = 1e15;
    uint8 internal constant DECIMALS_OFFSET = 6; // virtual-shares inflation defense

    // =================================================================
    // Immutable wiring + rule parameters
    // =================================================================

    ITransmuterTranche public immutable transmuter;
    IERC20 public immutable cdt;
    /// @notice The tranche this vault stakes into (collateral asset id).
    bytes32 public immutable trancheAsset;
    /// @notice Junior/senior side. SENIOR (false) is the default so exits are
    ///         free (junior exits need the switching-intent machinery).
    bool public immutable junior;

    /// @notice Curator registry (listing + payment ranking). May be `address(0)`
    ///         (unlisted deployments still auto-compound; they just don't rank).
    address public immutable registry;
    /// @notice The queue this vault bids into (read-only seam).
    ILiqQueueView public immutable liqQueue;
    /// @notice The oracle-floored sale route for won collateral.
    ISellRouterLite public immutable sellRouter;
    /// @notice Crank fee (bps of estimated gain). Immutable rule. Shared by
    ///         both cranks: the swap cranker's fee and the auction KICKER's
    ///         fee use the same basis (no second fee axis — HP-A15).
    uint256 public immutable crankFeeBps;
    /// @notice Dutch-auction exit leg (owner ruling 2026-09-02, HP-A15):
    ///         kick price = `auctionStartMultWad` × the TAKE-TIME oracle
    ///         value, decaying linearly over `auctionDuration` to the same
    ///         `100/(100+lowestTier)` floor the swap leg enforces. Both ends
    ///         ride the live oracle, so a falling market cannot open a
    ///         below-floor window mid-auction.
    uint256 public immutable auctionStartMultWad;
    uint256 public immutable auctionDuration;

    /// @dev Immutable tier ladder + weights (WADs summing need not be 1e18;
    ///      normalized by `_totalWeight`). Stored once in the constructor and
    ///      used AS-AUTHORED — there is no adaptive floor lifting it (owner
    ///      ruling 2026-09-02, docs/LQBIDDER-STATIC-TIER-DUAL-CRANK-DESIGN.md:
    ///      the slippage-EMA/ratchet floor was frozen-within-crisis at real
    ///      fill rates and the failure ratchet was a grief-to-inert surface;
    ///      queue competition is the CURATORS' concern — deploy a
    ///      differently-laddered vault). Per-collateral tiers are derived
    ///      off-chain and baked here.
    uint256[] private _tiers;
    uint256[] private _weights;
    uint256 private immutable _totalWeight;
    /// @notice Lowest rung of the ladder — the premium the sale floor is
    ///         anchored on: no venue may sell below `value·100/(100+lowestTier)`.
    uint256 public immutable lowestTier;

    // =================================================================
    // Ledgers
    // =================================================================

    /// @notice Idle CDT held by the vault (dust between enter and exit).
    ///         Never `balanceOf` (donation-inert).
    uint256 public idleLedger;

    // ---- frozen-split claim accumulator: collateral the vault could not
    //      compound, earmarked for the holders of record AT ACCRUAL ----
    /// @notice Collateral-wei owed per share, WAD-scaled. Only ever increases.
    uint256 public accClaimPerShareWad;
    /// @notice Per-holder snapshot of the accumulator (rewardDebt shape).
    mapping(address => uint256) public claimSnapshotWad;
    /// @notice Settled, unclaimed collateral per holder.
    mapping(address => uint256) public pendingClaim;
    /// @notice Total earmarked collateral. The crank may only sell
    ///         `balanceOf(this) - totalPendingCollateral - auctionAmount`.
    uint256 public totalPendingCollateral;

    // ---- Dutch-auction leg state (one auction at a time) ----
    /// @notice Collateral escrowed in the current auction. Non-zero after a
    ///         kick until fully taken, swept, or distributed in kind. The
    ///         tokens never leave the vault — every OTHER balance reader
    ///         subtracts this (the yBOLD-#146 sibling trap: a crank that
    ///         ignores auction-held balance double-sells it).
    uint256 public auctionAmount;
    /// @notice Timestamp the current auction was kicked (0 = never).
    uint64 public auctionStart;
    /// @notice Who kicked — receives the crank fee on each take.
    address public auctionKicker;
    // `lastSettledAssets` removed with `settleProtocolPayment`: it was purely
    // the fee's high-water baseline and had no other reader.

    // =================================================================
    // Events / errors
    // =================================================================

    event Elected(uint256 totalShares, uint256 totalElected);
    event CollateralSold(uint256 amountIn, uint256 cdtOut, uint256 saleFloor);
    event AuctionKicked(address indexed kicker, uint256 amount);
    event AuctionTaken(address indexed taker, uint256 amount, uint256 cost, uint256 feeCdt);
    event AuctionExpired(uint256 remainder);
    event Compounded(uint256 cdtIn, uint256 feeCdt, address indexed cranker);
    event CollateralAccrued(uint256 amount, uint256 feeColl, uint256 accPerShareWad, address indexed cranker);
    event PendingClaimed(address indexed holder, uint256 collateral, uint256 sharesMinted, bool asShares);
    event RedeemedAsComposition(
        address indexed caller,
        address indexed receiver,
        address indexed owner,
        uint256 shares,
        uint256 cdtOut,
        uint256 pairedOut
    );

    // `SharesNotTransferable` / `ReceiverMustBeSender` removed: shares are
    // transferable so they compose with other protocols, and withdrawal
    // authority is the ERC4626 owner/allowance rule (see `_withdraw`).
    error ZeroAddress();
    error BadLadder();
    error LqRegistryNotWired();
    error NothingToClaim();
    error ClaimSwapFailed();
    error AuctionActive();
    error AuctionInactive();
    error AuctionBadTake();
    error NothingToAuction();

    // =================================================================
    // Constructor — the ONLY place rule parameters are set
    // =================================================================

    struct Params {
        address transmuter;
        address cdt;
        bytes32 trancheAsset;
        bool junior;
        address registry; // optional (address(0) ⇒ unlisted)
        address liqQueue; // the queue this vault's bids live in
        address sellRouter; // UniswapV3SellWallRouter (collateral→CDT sales)
        /// @dev Crank fee, bps of the ESTIMATED GAIN (premium share of value
        ///      moved) — NEVER of gross proceeds: at a 1.4% avg premium a
        ///      gross-basis 3% fee exceeds the entire gain (fee on turnover).
        ///      Hard cap 500 (5%).
        uint256 crankFeeBps;
        /// @dev Auction leg curve (HP-A15, CAP-bounded in the constructor):
        ///      kick multiplier over the take-time oracle value
        ///      (WAD < m <= 2·WAD) and decay window (1h..3d).
        uint256 auctionStartMultWad;
        uint256 auctionDuration;
        string name;
        string symbol;
        uint256[] tiers;
        uint256[] weights;
    }

    constructor(Params memory p) ERC20(p.name, p.symbol) ERC4626(IERC20(p.cdt)) {
        if (p.transmuter == address(0) || p.cdt == address(0)) revert ZeroAddress();
        if (p.tiers.length == 0 || p.tiers.length != p.weights.length) revert BadLadder();

        transmuter = ITransmuterTranche(p.transmuter);
        cdt = IERC20(p.cdt);
        trancheAsset = p.trancheAsset;
        junior = p.junior;
        registry = p.registry;
        if (p.liqQueue == address(0) || p.sellRouter == address(0)) revert ZeroAddress();
        liqQueue = ILiqQueueView(p.liqQueue);
        sellRouter = ISellRouterLite(p.sellRouter);
        if (p.crankFeeBps > 500) revert BadLadder();
        crankFeeBps = p.crankFeeBps;
        // HP-A15 CAPs: the vault has no owner, so these code bounds are the
        // ENTIRE mitigation. Start must be strictly above oracle (a <=1×
        // start fills instantly at zero premium) and bounded so a mis-set
        // curve cannot stall price discovery; the window must be long enough
        // for takers to act and short enough not to lock collateral away
        // from the swap crank through a whole stress episode.
        if (p.auctionStartMultWad <= WAD || p.auctionStartMultWad > 2 * WAD) revert BadLadder();
        if (p.auctionDuration < 1 hours || p.auctionDuration > 3 days) revert BadLadder();
        auctionStartMultWad = p.auctionStartMultWad;
        auctionDuration = p.auctionDuration;

        // The ladder is used AS-AUTHORED, so a rung the queue would reject
        // must fail HERE, at deploy — with no adaptive clamp, a rung above the
        // queue's per-asset ceiling would just be silently refused by the
        // queue forever. Requires the queue to exist first (the canonical
        // deploy adds queues before vaults; the deploy-conformance sim gates
        // ordering regressions).
        ILiqQueueView.Queue memory q = liqQueue.getQueue(p.trancheAsset);
        if (!q.exists) revert BadLadder();
        uint256 tw;
        uint256 low;
        for (uint256 i = 0; i < p.tiers.length; i++) {
            uint256 t = p.tiers[i];
            if (p.weights[i] == 0) revert BadLadder();
            if (t < MIN_PREMIUM || t > q.maxPremium) revert BadLadder();
            if (low == 0 || t < low) low = t;
            _tiers.push(t);
            _weights.push(p.weights[i]);
            tw += p.weights[i];
        }
        _totalWeight = tw;
        lowestTier = low;

        // The vault pulls its own CDT into the tranche on every deposit.
        IERC20(p.cdt).forceApprove(p.transmuter, type(uint256).max);
    }

    // =================================================================
    // ERC-4626 identity
    // =================================================================

    function _decimalsOffset() internal pure override returns (uint8) {
        return DECIMALS_OFFSET;
    }

    /// @dev Shares ARE transferable (standard ERC20/4626 behaviour). The prior
    ///      block was a house rule inherited from the CuratorVault precedent,
    ///      not a safety invariant — nothing in this vault keys off share
    ///      ownership. Checked before lifting it:
    ///        * inflation attack — defended by `DECIMALS_OFFSET` virtual shares,
    ///          independent of transferability;
    ///        * donation / NAV grief — `idleLedger` never reads `balanceOf`, so
    ///          the vault is donation-inert;
    ///        * protocol fee — none exists on this template (see below);
    ///        * LQ elections — sized off the vault's TOTAL tranche shares, never
    ///          per-depositor, so who holds the 4626 shares is irrelevant;
    ///        * no owner, guardian, governance or per-user state exists to
    ///          capture by accumulating shares.
    ///      It also removes a real footgun: `maxWithdraw` clamps to liquid
    ///      assets, so a depositor could otherwise be stranded whenever the
    ///      tranche cannot be exited. A secondary market is the escape hatch.
    ///
    ///      TRANSFERABLE SHARES ARE WHY `_update` SETTLES THE CLAIM ACCUMULATOR:
    ///      accrued collateral belongs to the holders of record AT ACCRUAL. A
    ///      naive snapshot breaks on transfer (receiver inherits a stale
    ///      snapshot and claims the sender's accrual), so BOTH sides settle
    ///      before balances move — entitlement follows whoever held the shares
    ///      when it accrued, and transfers are claim-neutral.
    function _update(address from, address to, uint256 value) internal override {
        if (from != address(0)) _settleClaims(from);
        if (to != address(0)) _settleClaims(to);
        super._update(from, to, value);
    }

    /// @dev Move a holder's earned accrual into `pendingClaim`, reset their
    ///      snapshot. Zero-balance holders (incl. brand-new depositors) just
    ///      get the snapshot stamped to NOW — the overclaim guard.
    function _settleClaims(address holder) internal {
        uint256 acc = accClaimPerShareWad;
        uint256 snap = claimSnapshotWad[holder];
        if (acc > snap) {
            uint256 bal = balanceOf(holder);
            if (bal > 0) pendingClaim[holder] += Math.mulDiv(bal, acc - snap, WAD);
            claimSnapshotWad[holder] = acc;
        }
    }

    // =================================================================
    // totalAssets = idle CDT + tranche position @ current share rate
    // =================================================================

    /// @notice Tranche position value (deposit-asset = CDT units): the vault's
    ///         `userTranches` shares priced at the live tranche share rate
    ///         `total_staked / vault_token_supply`. This is exactly how the
    ///         Transmuter values a stake on exit (`vt × total_staked /
    ///         vault_token_supply`), so NAV == realizable value at peg.
    function tranchePosition() public view returns (uint256) {
        uint256 shares = transmuter.userTranches(address(this), trancheAsset, junior);
        if (shares == 0) return 0;
        (uint256 supply, uint256 staked) = transmuter.trancheStates(trancheAsset, junior);
        if (supply == 0) return 0;
        return shares.mulDiv(staked, supply);
    }

    function totalAssets() public view override returns (uint256) {
        return idleLedger + tranchePosition() + pendingCollateralValue();
    }

    /// @notice NAV-dip fix (H-2 analogue, docs/LQBIDDER-STATIC-TIER-DUAL-CRANK-
    ///         DESIGN.md §3): a fill debits the tranche position and credits
    ///         collateral in one of three places — (a) unclaimed on the
    ///         queue/registry, (b) vault-held awaiting sale, (c) auction
    ///         escrow. Excluding them made NAV dip by the fill and jump back
    ///         (+premium) on conversion, extractable by depositing into the
    ///         dip (PoC: test/LqBidderVaultNavDip.t.sol). All three are
    ///         valued here at the live oracle price discounted to the sale
    ///         floor `100/(100+lowestTier)` — the guaranteed-realizable mark
    ///         (the price both cranks are bound to beat), never optimistic.
    ///
    /// @dev    Holder-earmarked collateral (`totalPendingCollateral`) is
    ///         deliberately excluded: it belongs to specific holders of
    ///         record, not share NAV. Oracle-unsafe quote ⇒ 0 — the old
    ///         conservative dip, never a revert (a reverting `totalAssets`
    ///         would brick every deposit/withdraw exactly under stress).
    function pendingCollateralValue() public view returns (uint256) {
        address ct = liqQueue.collateralToken(trancheAsset);
        // (b) + (c): tokens in the vault, minus the holder earmark. Auction
        // escrow never leaves the vault, so one term covers both.
        uint256 amt = IERC20(ct).balanceOf(address(this)) - totalPendingCollateral;
        // (a): drained aggregate + closed-leg aggregate + open-leg pendings
        // (one bounded read per ladder rung).
        amt += liqQueue.claimableCollateral(trancheAsset, address(this));
        // The QUEUE's registry, not the transmuter's: `virtualBidOf` reads
        // through it, and this vault's legs are booked wherever ITS queue
        // credits them.
        address lqReg = liqQueue.lqRegistry();
        if (lqReg != address(0)) {
            amt += ILqRegistryViewLite(lqReg).legClaimable(trancheAsset, address(this));
            uint256 n = _tiers.length;
            for (uint256 i = 0; i < n; i++) {
                (uint256 bidId,) =
                    liqQueue.virtualBidOf(trancheAsset, _tiers[i], address(this), junior, trancheAsset);
                if (bidId != 0) amt += liqQueue.pendingCollateral(trancheAsset, bidId);
            }
        }
        if (amt == 0) return 0;
        try sellRouter.expectedCdtFor(ct, amt) returns (uint256 v) {
            return Math.mulDiv(v, 100, 100 + lowestTier);
        } catch {
            return 0;
        }
    }

    // =================================================================
    // Deposit / withdraw — enter/exit the tranche pro-rata
    // =================================================================

    /// @dev Pull CDT (super), then stake it into the tranche. The wrapper IS
    ///      the depositing user (`recipient == address(this)`).
    function _deposit(address caller, address receiver, uint256 assets, uint256 shares)
        internal
        override
        nonReentrant
    {
        // `receiver != caller` is allowed: the caller pays the CDT and names who
        // gets the shares. Depositing on someone's behalf can only ever credit
        // them, and routers/zappers need it. Nothing here keys off the receiver.
        super._deposit(caller, receiver, assets, shares); // pulls CDT → vault, mints shares
        idleLedger += assets;
        _enterTranche(assets);
        // No AUM reporting — organ-written by CuratorAllocator (see the note by
        // `_listed` below). A direct deposit earns this vault no tracked AUM.
    }

    /// @dev Exit enough tranche shares to realize `assets` CDT, deflating the
    ///      LQ election pro-rata first, then pay out (super).
    function _withdraw(
        address caller,
        address receiver,
        address owner_,
        uint256 assets,
        uint256 shares
    ) internal override nonReentrant {
        // WITHDRAWAL AUTHORITY IS SHARE OWNERSHIP, and nothing else.
        // The old `receiver != caller || owner_ != caller` gate forced
        // caller == receiver == owner. That was only tenable while `approve`
        // reverted — with no allowance possible, self-only was the ONLY
        // expressible rule. Now that shares are transferable so they can be used
        // in other protocols, that gate would break the very composability it is
        // meant to enable: a protocol holding these shares could never redeem
        // them, and a holder could never withdraw to a different address.
        //
        // `super._withdraw` enforces the correct rule for us — OZ's ERC4626
        // does `if (caller != owner) _spendAllowance(owner, caller, shares)`
        // before burning, so a third party may only redeem what the OWNER has
        // explicitly approved. That IS the ownership gate; re-adding a
        // caller-identity check on top would only re-break composability.
        uint256 have = idleLedger;
        if (have < assets) {
            _exitTrancheFor(assets - have);
        }
        super._withdraw(caller, receiver, owner_, assets, shares); // burns shares, sends CDT
        idleLedger -= assets;
        // No AUM reporting — organ-written by CuratorAllocator.
    }

    /// @notice Bounded to realizable liquidity: idle + the full tranche position
    ///         (a SENIOR post-onboarding position is freely exitable).
    function maxWithdraw(address owner_) public view override returns (uint256) {
        uint256 claim = convertToAssets(balanceOf(owner_));
        uint256 liquid = idleLedger + tranchePosition();
        return claim < liquid ? claim : liquid;
    }

    function maxRedeem(address owner_) public view override returns (uint256) {
        uint256 bal = balanceOf(owner_);
        uint256 maxA = maxWithdraw(owner_);
        uint256 claim = convertToAssets(bal);
        if (claim <= maxA) return bal;
        return convertToShares(maxA);
    }

    // =================================================================
    // Crank 1: elect (permissionless) — rule-based tier election
    // =================================================================

    /// @notice PERMISSIONLESS. Re-sync the LQ election to the current pooled
    ///         stake per the IMMUTABLE tier ladder: each tier is elected
    ///         proportional to its weight, `Σ elected ≤ shares` (the Transmuter
    ///         bound). Idempotent — safe to call any time; deposits raise the
    ///         target, withdrawals lower it. Requires the Transmuter's LQ
    ///         registry to be wired (else `toggleLqBid` reverts `NotWired`).
    function elect() external nonReentrant {
        if (transmuter.lqRegistry() == address(0)) revert LqRegistryNotWired();
        uint256 shares = transmuter.userTranches(address(this), trancheAsset, junior);
        // Bid the ladder AS-AUTHORED. Every rung is constructor-checked into
        // [MIN_PREMIUM, queue.maxPremium], so there is no zero/unprofitable
        // band to skip and no clamp to apply.
        uint256 n = _tiers.length;
        uint256 totalElected;
        for (uint256 i = 0; i < n; i++) {
            uint256 tier = _tiers[i];
            uint256 desired = shares.mulDiv(_weights[i], _totalWeight);
            uint256 curElected = transmuter.lqElected(address(this), trancheAsset, junior, trancheAsset, tier);
            if (desired > curElected) {
                transmuter.toggleLqBid(trancheAsset, junior, trancheAsset, tier, desired - curElected);
            } else if (curElected > desired) {
                transmuter.untoggleLqBid(trancheAsset, junior, trancheAsset, tier, curElected - desired);
            }
            totalElected += desired;
        }
        emit Elected(shares, totalElected);
    }

    // NO PROTOCOL PAYMENT HERE — `settleProtocolPayment` was removed.
    // LQ bidders do not pay the protocol; DEPLOYMENT VENUES do. This template is
    // an LQ bidder, and the venue is a SEPARATE wrapper that holds a position in
    // it, so the fee has no base here: the winnings it purported to tax are
    // per-bidder collateral claims that never enter this vault's NAV. Charging a
    // rate on a gain that cannot occur is worse than charging nothing — it
    // implies a revenue model the contract does not have.
    //
    // If a fee is ever wanted, it belongs on the venue wrapper, not here.

    // =================================================================
    // Crank 2/3: declared-rate sync (permissionless)
    //
    // `syncAum()` was DELETED here (owner ruling T3, closes R15). It pushed
    // `setAum(totalAssets())` — a LEVEL derived from external marks
    // (`tranchePosition()` reads the Transmuter's tranche rate,
    // `pendingCollateralValue()` quotes through `sellRouter.expectedCdtFor`),
    // any of which moving toward zero drove the ranking denominator to ~0 and
    // bought the top of the redemption ladder for free. AUM is now
    // flow-accumulated by the `CuratorAllocator` ORGAN at the moment it routes
    // capital in or out — this vault reports nothing at all. There is
    // deliberately no crank and no vault-side reporting: a permissionless
    // level-push, and a self-reported flow, are both the shape being removed.
    // =================================================================

    /// @notice PERMISSIONLESS. Declare this vault's protocol rate to the
    ///         registry as ZERO — an LQ bidder takes no protocol fee, so a
    ///         non-zero declaration would misrank it against curator vaults that
    ///         genuinely charge. Constant by construction ⇒ zero discretion; the
    ///         registry's 7d gate throttles spam.
    function syncDeclaredRate() external {
        if (_listed()) {
            ICuratorRegistryLite(registry).declareRate(address(this), 0);
        }
    }

    // =================================================================
    // Sale floor — static, oracle-anchored
    // =================================================================

    // The adaptive premium loop (slippage EMA + failure ratchet +
    // `effectiveTiers` lift) was DELETED by owner ruling 2026-09-02
    // (docs/LQBIDDER-STATIC-TIER-DUAL-CRANK-DESIGN.md §1): at real fill rates
    // it was frozen-within-crisis, and the ratchet was a grief-to-inert
    // surface. Do not reintroduce it — a mispriced ladder is corrected by
    // deploying a differently-laddered vault, not by on-chain estimation.
    //
    // `saleFloorFor(uint256)` remains retired to RuleVaultLens
    // (docs/LENS-MIGRATION-MAP.md, wave 1): `_attemptSale` derives the
    // `value·100/(100+lowestTier)` floor inline below; the lens re-derives it
    // from the public `lowestTier` immutable. Bytes cut here count double —
    // the deployer embeds this contract's creation code.

    /// @dev Attempt to sell `amount` of won collateral for CDT under the sale
    ///      floor `oracleValue·100/(100+lowestTier)` — the solvency guard: the
    ///      collateral was won at >= lowestTier premium, so recovering the
    ///      floor keeps every fill non-negative for depositors. Returns CDT
    ///      received (0 ⇒ not sold; the collateral stays held — never sold at
    ///      a loss). A quote revert (oracle unsafe / token unconfigured) or a
    ///      below-floor swap revert both leave state untouched: with no
    ///      estimator to feed, a failed sale is simply "retry later" (or let
    ///      the auction leg clear it).
    function _attemptSale(uint256 amount) internal returns (uint256 cdtOut) {
        if (amount == 0) return 0;

        address ct = liqQueue.collateralToken(trancheAsset);
        uint256 expected;
        try sellRouter.expectedCdtFor(ct, amount) returns (uint256 e) {
            expected = e;
        } catch {
            return 0;
        }
        if (expected == 0) return 0;

        uint256 saleFloor = Math.mulDiv(expected, 100, 100 + lowestTier);
        IERC20(ct).forceApprove(address(sellRouter), amount);
        try sellRouter.sellToCdtFrom(ct, amount, saleFloor) returns (uint256 out) {
            emit CollateralSold(amount, out, saleFloor);
            cdtOut = out;
        } catch {
            IERC20(ct).forceApprove(address(sellRouter), 0);
        }
    }

    function tiers() external view returns (uint256[] memory) {
        return _tiers;
    }

    function weights() external view returns (uint256[] memory) {
        return _weights;
    }

    function totalWeight() external view returns (uint256) {
        return _totalWeight;
    }

    // `trancheShares()` retired to RuleVaultLens (docs/LENS-MIGRATION-MAP.md,
    // wave 1): convenience wrapper over the Transmuter's public `userTranches`
    // mapping, keyed by this vault's public immutables.

    // =================================================================
    // Non-standard redeem — take the composition the pool actually holds
    // =================================================================

    /// @notice Redeem `shares` and receive whatever the pool can actually pay:
    ///         CDT, the paired asset, or both.
    ///
    ///         WHY THIS EXISTS. Standard `withdraw`/`redeem` must settle in
    ///         `asset()` (CDT) to stay ERC-4626-honest, so they revert when the
    ///         pool's escrow-free CDT cannot cover the exit. But the liquidity
    ///         is not missing in that case — it is sitting in the OTHER leg.
    ///         Halting a withdrawal because the pool holds USDC instead of CDT
    ///         punishes the depositor for a composition they did not choose, and
    ///         it bites hardest exactly when they most want out. This is the
    ///         opt-in escape hatch: same claim, paid in kind.
    ///
    ///         Valuation stays CDT-denominated — `previewRedeem` prices the
    ///         claim, and only the PAYOUT composition varies. Authority is the
    ///         same ERC-4626 owner/allowance rule as `redeem`.
    /// @return cdtOut    CDT delivered to `receiver`.
    /// @return pairedOut Paired asset delivered to `receiver`.
    function redeemAsComposition(uint256 shares, address receiver, address owner_)
        external
        nonReentrant
        returns (uint256 cdtOut, uint256 pairedOut)
    {
        if (shares == 0 || receiver == address(0)) revert ZeroAddress();
        if (shares > balanceOf(owner_)) revert BadLadder();
        if (_msgSender() != owner_) _spendAllowance(owner_, _msgSender(), shares);

        uint256 assets = previewRedeem(shares);

        address pairedTok = transmuter.pairedAsset();
        uint256 pairedPre = pairedTok == address(0) ? 0 : IERC20(pairedTok).balanceOf(address(this));

        uint256 have = idleLedger;
        if (have < assets) {
            // Credits `idleLedger` with the CDT leg; any paired leg lands as a
            // raw balance, which is precisely what we forward below.
            _exitTrancheFor(assets - have);
        }

        uint256 pairedGot =
            pairedTok == address(0) ? 0 : IERC20(pairedTok).balanceOf(address(this)) - pairedPre;

        // Pay the CDT leg up to the claim, then the paired leg realized by this
        // exit. Capping at `assets` keeps a redeemer from reaching past their
        // own claim into idle CDT that belongs to everyone else.
        cdtOut = idleLedger < assets ? idleLedger : assets;
        pairedOut = pairedGot;

        _burn(owner_, shares);
        if (cdtOut > 0) {
            idleLedger -= cdtOut;
            IERC20(address(cdt)).safeTransfer(receiver, cdtOut);
        }
        if (pairedOut > 0) IERC20(pairedTok).safeTransfer(receiver, pairedOut);

        // No AUM reporting — organ-written by CuratorAllocator. Note this path
        // pays out in kind (CDT + paired), so it is not one the allocator can
        // drive: an allocator-held position exits through `unwind`/`redeem`,
        // which debits routed principal there.

        emit RedeemedAsComposition(_msgSender(), receiver, owner_, shares, cdtOut, pairedOut);
    }

    // =================================================================
    // Compound crank + frozen-split claims
    // =================================================================

    /// @notice PERMISSIONLESS. Claim this vault's liquidation winnings from the
    ///         queue and convert them: on a clearing sale the CDT (net of the
    ///         crank fee) compounds straight back into the tranche; on a failed
    ///         sale it simply holds — retry later, or let the auction leg
    ///         clear it. The in-kind accrual (`accClaimPerShareWad`) is now
    ///         triggered by an EXPIRED-UNFILLED auction (`distributeInKind`),
    ///         revealed-price evidence that even the floor doesn't clear —
    ///         not by an on-chain estimate.
    ///
    ///         FEE: `crankFeeBps` of the ESTIMATED GAIN — `moved·L/(100+L)`,
    ///         the premium share of the value moved, priced at the LOWEST
    ///         ladder rung (underestimates for higher-tier lots ⇒ errs against
    ///         the cranker). Paid in CDT when compounding, and NOT AT ALL on a
    ///         no-op retry: paying on bare failure would let a bot bleed the
    ///         vault by spam-cranking through a bad-liquidity window.
    function compound() external nonReentrant returns (uint256 compounded, uint256 feePaid) {
        // Claim whatever the queue owes; swallow "nothing owed".
        try liqQueue.claimLiquidations(trancheAsset, new uint256[](0)) {} catch {}
        _sweepExpiredAuction();

        IERC20 ct = IERC20(liqQueue.collateralToken(trancheAsset));
        // Auction-escrowed collateral is NOT free (yBOLD-#146 sibling): the
        // tokens sit in this vault's balance while a take may land any block.
        uint256 freeBal = ct.balanceOf(address(this)) - totalPendingCollateral - auctionAmount;
        if (freeBal == 0) return (0, 0);

        uint256 cdtOut = _attemptSale(freeBal);
        if (cdtOut > 0) {
            uint256 fee =
                Math.mulDiv(Math.mulDiv(cdtOut, lowestTier, 100 + lowestTier), crankFeeBps, 10_000);
            if (fee > 0) cdt.safeTransfer(msg.sender, fee);
            uint256 net = cdtOut - fee;
            idleLedger += net;
            _enterTranche(net); // compound!
            emit Compounded(net, fee, msg.sender);
            return (net, fee);
        }
        // else: held — no state advance, no fee.
    }

    /// @notice Take your frozen-split entitlement. `asShares = false` transfers
    ///         the raw collateral. `asShares = true` sells YOUR slice through
    ///         the same floored sale path and mints vault shares at the
    ///         prevailing rate — the compounding of the lot is recovered for
    ///         you personally, and since the shares are priced by
    ///         `previewDeposit` BEFORE the proceeds enter NAV, nobody else is
    ///         diluted in either direction.
    ///
    /// @dev    Per-holder conversion deliberately: a pooled convert-then-split
    ///         needs epoch accounting across conversions at different prices;
    ///         per-holder each claimant clears at their own moment's price with
    ///         one accumulator and zero epochs. A failed swap REVERTS (take
    ///         collateral instead, or retry later) rather than part-filling.
    function claimPending(bool asShares) external nonReentrant returns (uint256 collateral, uint256 shares) {
        _settleClaims(msg.sender);
        collateral = pendingClaim[msg.sender];
        if (collateral == 0) revert NothingToClaim();
        pendingClaim[msg.sender] = 0;
        totalPendingCollateral -= collateral;

        IERC20 ct = IERC20(liqQueue.collateralToken(trancheAsset));
        if (!asShares) {
            ct.safeTransfer(msg.sender, collateral);
            emit PendingClaimed(msg.sender, collateral, 0, false);
            return (collateral, 0);
        }

        uint256 cdtOut = _attemptSale(collateral);
        if (cdtOut == 0) revert ClaimSwapFailed();
        shares = previewDeposit(cdtOut); // rate BEFORE proceeds enter NAV
        idleLedger += cdtOut;
        _enterTranche(cdtOut);
        _mint(msg.sender, shares);
        emit PendingClaimed(msg.sender, collateral, shares, true);
    }

    // =================================================================
    // Crank leg 2: Dutch auction (owner ruling 2026-09-02, HP-A15)
    // =================================================================
    //
    // The swap crank assumes an incentivized cranker but is most likely
    // altruistic and may not fire under stress; auction TAKERS are
    // self-incentivized (their profit is the fill). Dual-crank = calm
    // execution from the router + stress liveness from the auction
    // (docs/LQBIDDER-STATIC-TIER-DUAL-CRANK-DESIGN.md §2,
    // docs/RESEARCH-LIQ-EXIT-MODEL-SIM.md). One auction at a time.

    /// @notice True while the current auction can still be taken.
    function auctionActive() public view returns (bool) {
        return auctionAmount > 0 && block.timestamp < auctionStart + auctionDuration;
    }

    /// @dev Price multiplier over the take-time oracle value: linear decay
    ///      from `auctionStartMultWad` to the sale floor `100/(100+lowestTier)`
    ///      over `auctionDuration`. Both ends ride the LIVE oracle — a
    ///      falling market cannot open a below-floor window mid-auction, and
    ///      at expiry the terminal price IS the swap leg's solvency floor.
    function auctionPriceMultWad() public view returns (uint256) {
        uint256 floorMult = Math.mulDiv(WAD, 100, 100 + lowestTier);
        uint256 elapsed = block.timestamp - auctionStart;
        if (elapsed >= auctionDuration) return floorMult;
        return floorMult
            + Math.mulDiv(auctionStartMultWad - floorMult, auctionDuration - elapsed, auctionDuration);
    }

    /// @notice PERMISSIONLESS. Open an auction over all free won collateral.
    ///         Claims from the queue first (same poke as `compound`), sweeps
    ///         an expired auction, and reverts while one is still live. The
    ///         kicker is recorded and earns the crank fee on every take —
    ///         kicking itself pays nothing (no state advance until a take
    ///         lands, so kick-spam earns nothing; same "no fee on no-op" rule
    ///         as `compound`).
    function kickAuction() external nonReentrant {
        try liqQueue.claimLiquidations(trancheAsset, new uint256[](0)) {} catch {}
        _sweepExpiredAuction();
        if (auctionAmount > 0) revert AuctionActive();

        IERC20 ct = IERC20(liqQueue.collateralToken(trancheAsset));
        uint256 freeBal = ct.balanceOf(address(this)) - totalPendingCollateral;
        if (freeBal == 0) revert NothingToAuction();
        // Oracle must be safe to kick (takes would revert anyway — kicking
        // blind would only lock the lot away from the swap crank), and the
        // lot must clear the dust gate (donation-grief guard).
        uint256 value = sellRouter.expectedCdtFor(address(ct), freeBal);
        if (value < MIN_KICK_VALUE) revert NothingToAuction();

        auctionAmount = freeBal;
        auctionStart = uint64(block.timestamp);
        auctionKicker = msg.sender;
        emit AuctionKicked(msg.sender, freeBal);
    }

    /// @notice CDT cost to take `amount` of the live auction right now.
    function auctionQuote(uint256 amount) public view returns (uint256) {
        uint256 value =
            sellRouter.expectedCdtFor(liqQueue.collateralToken(trancheAsset), amount);
        return Math.mulDiv(value, auctionPriceMultWad(), WAD, Math.Rounding.Ceil);
    }

    /// @notice PERMISSIONLESS (searcher). Buy `amount` of the live auction at
    ///         the current decayed price; `maxCost` is the taker's own
    ///         slippage guard. Proceeds (net of the kicker fee) compound
    ///         straight back into the tranche.
    function takeAuction(uint256 amount, uint256 maxCost)
        external
        nonReentrant
        returns (uint256 cost)
    {
        if (!auctionActive()) revert AuctionInactive();
        if (amount == 0 || amount > auctionAmount) revert AuctionBadTake();

        cost = auctionQuote(amount); // reverts when the oracle is unsafe
        if (cost == 0 || cost > maxCost) revert AuctionBadTake();

        cdt.safeTransferFrom(msg.sender, address(this), cost);
        auctionAmount -= amount;

        // Same estimated-gain fee basis as the swap crank, paid to the KICKER
        // (the taker needs no fee — their profit is the fill).
        uint256 fee =
            Math.mulDiv(Math.mulDiv(cost, lowestTier, 100 + lowestTier), crankFeeBps, 10_000);
        if (fee > 0) cdt.safeTransfer(auctionKicker, fee);
        uint256 net = cost - fee;
        idleLedger += net;
        _enterTranche(net); // compound!

        IERC20(liqQueue.collateralToken(trancheAsset)).safeTransfer(msg.sender, amount);
        emit AuctionTaken(msg.sender, amount, cost, fee);
    }

    /// @notice PERMISSIONLESS. Hand the remainder of an EXPIRED auction to the
    ///         holders of record at a frozen per-share split. The gate is the
    ///         point: the price walked every level from `startMult×oracle`
    ///         down to the solvency floor and nobody took — revealed-price
    ///         evidence that even the floor doesn't clear (strictly better
    ///         than the deleted EMA estimate). Fresh winnings can never be
    ///         forced in-kind: a full auction must run and fail first.
    ///         Competes permissionlessly with `compound()` (re-sell) and
    ///         `kickAuction()` (re-auction) for the same lot; whichever fires
    ///         first wins, and each advances state honestly.
    function distributeInKind() external nonReentrant returns (uint256 amt, uint256 feePaid) {
        if (auctionAmount == 0) revert AuctionInactive();
        if (auctionActive()) revert AuctionActive();
        if (totalSupply() == 0) revert NothingToClaim();

        uint256 rem = auctionAmount;
        auctionAmount = 0;
        emit AuctionExpired(rem);

        IERC20 ct = IERC20(liqQueue.collateralToken(trancheAsset));
        // Accrual is real state advance ⇒ the cranker is paid (in collateral),
        // same basis as every other fee here.
        feePaid = Math.mulDiv(Math.mulDiv(rem, lowestTier, 100 + lowestTier), crankFeeBps, 10_000);
        if (feePaid > 0) ct.safeTransfer(msg.sender, feePaid);
        amt = rem - feePaid;
        accClaimPerShareWad += Math.mulDiv(amt, WAD, totalSupply());
        totalPendingCollateral += amt;
        emit CollateralAccrued(amt, feePaid, accClaimPerShareWad, msg.sender);
    }

    /// @dev An expired auction's remainder returns to the free pool the next
    ///      time a crank touches it (compound resells it; kick re-auctions
    ///      it). Zeroing here is what makes `distributeInKind` lose the race
    ///      once another crank has already claimed the lot.
    function _sweepExpiredAuction() internal {
        if (auctionAmount > 0 && !auctionActive()) {
            emit AuctionExpired(auctionAmount);
            auctionAmount = 0;
        }
    }

    // =================================================================
    // Internal helpers
    // =================================================================

    function _enterTranche(uint256 amount) internal {
        if (amount == 0) return;
        (bytes32[] memory a, bool[] memory j, uint256[] memory v) = _single(amount);
        transmuter.enterVault(address(this), amount, 0, a, j, v, bytes32(0));
        idleLedger -= amount; // CDT moved out of the vault into the tranche
    }

    /// @dev Exit enough tranche shares to realize at least `wantAssets` CDT,
    ///      deflating the LQ election pro-rata first. Credits `idleLedger` by
    ///      the CDT actually received.
    function _exitTrancheFor(uint256 wantAssets) internal {
        uint256 shares = transmuter.userTranches(address(this), trancheAsset, junior);
        if (shares == 0) return;
        (uint256 supply, uint256 staked) = transmuter.trancheStates(trancheAsset, junior);
        if (supply == 0 || staked == 0) return;

        // vt to burn = ceil(wantAssets × supply / staked), clamped to holdings.
        uint256 vt = wantAssets.mulDiv(supply, staked, Math.Rounding.Ceil);
        if (vt > shares) vt = shares;
        if (vt == 0) return;

        _deflateElections(vt, shares);

        uint256 pre = cdt.balanceOf(address(this));
        (bytes32[] memory a, bool[] memory j, uint256[] memory v) = _single(vt);
        transmuter.exitVault(
            address(this), address(this), a, j, v, ITransmuterTranche.WithdrawAs.CDT
        );
        idleLedger += cdt.balanceOf(address(this)) - pre;

        // DELIBERATELY NO "must settle in CDT" GUARD HERE.
        // `WithdrawAs.CDT` is a preference, not a guarantee — a CDT-thin pool
        // can settle partly in the paired asset. Reverting on that would halt a
        // withdrawal while the liquidity plainly exists, just in the other leg,
        // and it would bite hardest exactly when depositors most want out.
        //
        // Withdrawals halt in ONE place only: the CDT-position repayment path,
        // where the pool may not lawfully pay (`Transmuter.repayUserDebt` ⇒
        // `RepayExceedsFreeCdt`). That call is specific and siloed; everything
        // else lets the user take what is there.
        //
        // The residual — paired arriving at a CDT-denominated `idleLedger` — is
        // NOT solved by a revert. It is solved by the non-standard redeem
        // (let the withdrawer take the composition the pool actually holds).
        // Tracked as pending work; do not "fix" this by reintroducing a guard.
    }

    /// @dev Reduce each tier's election by its pro-rata share of the shares
    ///      being exited, keeping `Σ elected ≤ remaining shares`.
    function _deflateElections(uint256 vt, uint256 shares) internal {
        uint256 n = _tiers.length;
        for (uint256 i = 0; i < n; i++) {
            uint256 tier = _tiers[i];
            uint256 elected = transmuter.lqElected(address(this), trancheAsset, junior, trancheAsset, tier);
            if (elected == 0) continue;
            uint256 reduce = elected.mulDiv(vt, shares);
            if (reduce > elected) reduce = elected;
            if (reduce > 0) {
                transmuter.untoggleLqBid(trancheAsset, junior, trancheAsset, tier, reduce);
            }
        }
    }

    function _listed() internal view returns (bool) {
        return registry != address(0) && ICuratorRegistryLite(registry).isListed(address(this));
    }

    // Protocol-tracked AUM — NOT REPORTED HERE, DELIBERATELY. The `_creditAum`
    // / `_debitAum` helpers were DELETED along with the older `syncAum()` crank
    // (see the note above `syncDeclaredRate`). The ledger is written by the
    // `CuratorAllocator` organ in the same transaction it routes capital, the
    // same shape as `Transmuter.drawnOf`. A vault that reports its own AUM is
    // the measured subject authoring the measurement — the exact defect class
    // T3/R15 removes. Capital that did not enter through the allocator earns
    // this vault no tracked AUM; that is the containment rule, not a gap.

    function _single(uint256 amount)
        internal
        view
        returns (bytes32[] memory a, bool[] memory j, uint256[] memory v)
    {
        a = new bytes32[](1);
        j = new bool[](1);
        v = new uint256[](1);
        a[0] = trancheAsset;
        j[0] = junior;
        v[0] = amount;
    }

}
