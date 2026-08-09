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
}

/// @dev Minimal seam to `contracts/UniswapV3SellWallRouter.sol` — the two
///      PERMISSIONLESS surfaces added for rule vaults: an oracle quote and the
///      pull-based, oracle-floored collateral→CDT sale. Both revert when the
///      oracle is unsafe, which this vault treats as "no information" (neither
///      a sale nor a slippage observation).
interface ISellRouterLite {
    function expectedCdtFor(address tokenIn, uint256 amountIn) external view returns (uint256);
    function sellToCdtFrom(address tokenIn, uint256 amountIn, uint256 minCdtOut) external returns (uint256);
}

interface ICuratorRegistryLite {
    function isListed(address vault) external view returns (bool);
    function setAum(uint256 aum) external;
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
///         cranks (`elect`, `syncAum`, `syncDeclaredRate`).
///
///         NO PROTOCOL FEE. LQ bidders do not pay the protocol — deployment
///         venues do — and the venue is a separate wrapper holding a position
///         in this vault.
contract LqBidderVault is ERC4626, ReentrancyGuardTransient {
    using SafeERC20 for IERC20;
    using Math for uint256;

    uint256 internal constant WAD = 1e18;
    /// @dev Mirror of `LiqQueue.MIN_PREMIUM` / `MAX_PREMIUM` (integer percent).
    ///      Bids outside this band are rejected by the queue.
    uint256 internal constant MIN_PREMIUM = 1;
    uint256 internal constant MAX_PREMIUM = 50;
    /// @dev Minimum gas required before attempting a collateral sale. Guards
    ///      the failure-ratchet against gas-shaping: without it, a caller could
    ///      give the crank just enough gas that the inner swap OOGs (caught by
    ///      the try/catch with the 1/64 remainder) while the outer call
    ///      completes, forging a "slippage failure" out of thin air.
    uint256 internal constant MIN_SALE_GAS = 500_000;
    /// @dev Sales whose oracle value is below this NEVER touch the premium
    ///      loop: no EMA observation, no ratchet release. Without it a 1-wei
    ///      collateral donation is a PERMANENT kill: `expected = 1` makes the
    ///      sale floor round to 0, the V3 swap outputs 0, `0 >= 0` "succeeds",
    ///      and `_observeSlippage` records 100% slippage — spiking the EMA past
    ///      the queue ceiling. The vault then holds no bids, wins no collateral,
    ///      and with nothing left to sell there is NO future observation to pull
    ///      the EMA back down. No owner, no setter ⇒ bricked forever, for one
    ///      wei. CDT is fixed at 18 decimals protocol-wide, so an absolute
    ///      constant (0.001 CDT) is safe: dust to any real claim, enormous to
    ///      any donation grief.
    uint256 internal constant MIN_EMA_SAMPLE = 1e15;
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
    /// @notice EMA weight per observation (WAD) and the safety margin (WAD)
    ///         added before the tier floor is derived. Both immutable.
    uint256 public immutable slippageAlphaWad;
    uint256 public immutable slippageMarginWad;
    /// @notice The queue this vault bids into (read-only seam).
    ILiqQueueView public immutable liqQueue;
    /// @notice The oracle-floored sale route for won collateral.
    ISellRouterLite public immutable sellRouter;
    /// @notice Crank fee (bps of estimated gain). Immutable rule.
    uint256 public immutable crankFeeBps;

    /// @dev Immutable tier ladder + weights (WADs summing need not be 1e18;
    ///      normalized by `_totalWeight`). Stored once in the constructor.
    uint256[] private _tiers;
    uint256[] private _weights;
    uint256 private immutable _totalWeight;

    // =================================================================
    // Ledgers
    // =================================================================

    /// @notice Idle CDT held by the vault (dust between enter and exit).
    ///         Never `balanceOf` (donation-inert).
    uint256 public idleLedger;
    /// @notice Exponential moving average of REALIZED sale slippage (WAD),
    ///         measured as `1 - cdtOut / oracleValue` on every successful
    ///         compound. One slot, O(1) update — a TWAP observation array is
    ///         unnecessary and, at Liquity-like fill rates (~1 fill/month for a
    ///         25%-share vault), would not have enough samples to justify itself
    ///         anyway. This steers THROUGHPUT (which tier to bid), never
    ///         solvency — losses are prevented by the sale floor, not by this
    ///         estimate being right.
    uint256 public slippageEmaWad;
    /// @notice Hard tier floor learned from FAILED sales. A sale priced at tier
    ///         L's break-even that reverts PROVES the minimum profitable tier is
    ///         at least L+1 — an exact implication, not an estimate, which is
    ///         why it bypasses the EMA. Held only until the next successful
    ///         sale (0 = released): its sole job is escaping the bootstrap
    ///         deadlock where a too-optimistic initial estimate makes every
    ///         sale fail and (previously) nothing ever updated the estimate.
    uint256 public tierFloorRatchet;

    // ---- frozen-split claim accumulator: collateral the vault could not
    //      compound, earmarked for the holders of record AT ACCRUAL ----
    /// @notice Collateral-wei owed per share, WAD-scaled. Only ever increases.
    uint256 public accClaimPerShareWad;
    /// @notice Per-holder snapshot of the accumulator (rewardDebt shape).
    mapping(address => uint256) public claimSnapshotWad;
    /// @notice Settled, unclaimed collateral per holder.
    mapping(address => uint256) public pendingClaim;
    /// @notice Total earmarked collateral. The crank may only sell
    ///         `balanceOf(this) - totalPendingCollateral`.
    uint256 public totalPendingCollateral;
    // `lastSettledAssets` removed with `settleProtocolPayment`: it was purely
    // the fee's high-water baseline and had no other reader.

    // =================================================================
    // Events / errors
    // =================================================================

    event Elected(uint256 totalShares, uint256 totalElected);
    event AumSynced(uint256 aum);
    event SlippageObserved(uint256 observedWad, uint256 emaWad, uint256 tierFloor);
    event SaleFailedTierRatchet(uint256 lowestTierTried, uint256 ratchetTo, uint256 tierFloor);
    event CollateralSold(uint256 amountIn, uint256 cdtOut, uint256 saleFloor);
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
    error InsufficientGasForSale();
    error NothingToClaim();
    error ClaimSwapFailed();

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
        /// @dev Bootstrap slippage estimate (WAD) before any fill is observed,
        ///      and the EMA weight for each new observation. Per-instance: a
        ///      thin-liquidity collateral wants a higher bootstrap and a slower
        ///      alpha than a deep one. Immutable ⇒ still zero-discretion.
        uint256 slippageBootstrapWad;
        uint256 slippageAlphaWad;
        /// @dev Safety margin added on top of the EMA before choosing a tier.
        uint256 slippageMarginWad;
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
        if (p.slippageAlphaWad == 0 || p.slippageAlphaWad > WAD) revert BadLadder();
        // The margin is doing THREE jobs and the minimum reflects the
        // strictest: (1) it is the MINIMUM PROFIT PER FILL — the lowest rung
        // bids at `ceil(breakEven + margin)`, so profit-per-fill >= margin, and
        // a dust margin makes the cheapest bids near-free liquidations for the
        // borrower's counterparty; (2) it guarantees the failure ratchet makes
        // strict progress past WAD flooring; (3) it damps the EMA/tier-boundary
        // oscillation. 1e15 = 0.1% minimum profit per fill.
        if (p.slippageMarginWad < 1e15) revert BadLadder();
        if (p.crankFeeBps > 500) revert BadLadder();
        crankFeeBps = p.crankFeeBps;
        if (p.slippageBootstrapWad >= WAD || p.slippageMarginWad >= WAD) revert BadLadder();
        slippageAlphaWad = p.slippageAlphaWad;
        slippageMarginWad = p.slippageMarginWad;
        slippageEmaWad = p.slippageBootstrapWad;

        uint256 tw;
        for (uint256 i = 0; i < p.tiers.length; i++) {
            if (p.weights[i] == 0) revert BadLadder();
            _tiers.push(p.tiers[i]);
            _weights.push(p.weights[i]);
            tw += p.weights[i];
        }
        _totalWeight = tw;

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
        return idleLedger + tranchePosition();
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
        // Bid the EFFECTIVE ladder: the immutable shape lifted to the current
        // profitable floor. Bidding `_tiers` raw would keep quoting premiums
        // that no longer clear execution cost.
        uint256[] memory eff = effectiveTiers();
        uint256 n = eff.length;
        uint256 totalElected;
        for (uint256 i = 0; i < n; i++) {
            uint256 tier = eff[i];
            if (tier == 0) continue; // unprofitable band — hold no bid here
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
    // Crank 2/3: AUM + declared-rate sync (permissionless)
    // =================================================================

    /// @notice PERMISSIONLESS. Report current AUM (CDT-value WAD) to the
    ///         registry so the ranking denominator tracks real capital.
    function syncAum() external {
        if (_listed()) {
            uint256 ta = totalAssets();
            ICuratorRegistryLite(registry).setAum(ta);
            emit AumSynced(ta);
        }
    }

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
    // Views
    // =================================================================

    // =================================================================
    // Premium management — adaptive floor, immutable shape
    // =================================================================

    /// @notice Smallest integer premium tier that still profits at `slippageWad`.
    ///
    /// @dev    A fill spends `C` and returns collateral worth `C*(1+P)`, sold for
    ///         `C*(1+P)*(1-S)`. Break-even is `(1+P)*(1-S) = 1`, i.e.
    ///
    ///             P >= S / (1 - S)
    ///
    ///         Bidding below that loses money on EVERY fill — a tier-1 bid into
    ///         2% slippage burns ~1.02% of principal per fill, more than the
    ///         premium earns. Rounds UP to the next whole percent, since the
    ///         queue only accepts integer tiers, and clamps into
    ///         `[MIN_PREMIUM, MAX_PREMIUM]`.
    /// @param  slippageWad expected round-trip sale slippage, WAD
    function minProfitableTier(uint256 slippageWad) public pure returns (uint256) {
        if (slippageWad >= WAD) return MAX_PREMIUM;
        // pWad = S / (1 - S)
        uint256 pWad = Math.mulDiv(slippageWad, WAD, WAD - slippageWad);
        // ceil to whole percent
        uint256 tier = Math.mulDiv(pWad, 100, WAD, Math.Rounding.Ceil);
        if (tier < MIN_PREMIUM) return MIN_PREMIUM;
        if (tier > MAX_PREMIUM) return MAX_PREMIUM;
        return tier;
    }

    /// @notice The tier the vault currently refuses to bid below: the profitable
    ///         tier for `slippageEma + margin`.
    function currentTierFloor() public view returns (uint256) {
        uint256 s = slippageEmaWad + slippageMarginWad;
        if (s >= WAD) s = WAD - 1;
        uint256 t = minProfitableTier(s);
        uint256 r = tierFloorRatchet;
        return r > t ? r : t;
    }

    /// @notice True when NO tier the queue accepts is profitable at current
    ///         expected slippage, i.e. the profitable floor exceeds the queue's
    ///         `maxPremium`.
    ///
    /// @dev    The correct response is to bid NOTHING, not to bid unprofitably
    ///         and not to revert. Reverting would brick `elect()` — a
    ///         permissionless crank — for as long as execution stayed expensive,
    ///         which is precisely when the vault most needs to be able to
    ///         withdraw its bids.
    function noProfitableTier() public view returns (bool) {
        uint256 maxPremium = liqQueue.getQueue(trancheAsset).maxPremium;
        return currentTierFloor() > maxPremium;
    }

    /// @notice The ladder actually bid: the immutable SHAPE lifted to the
    ///         current profitable floor. Weights never change; only the floor
    ///         moves, and only as a pure function of observed slippage. So the
    ///         vault re-prices itself with no owner and no setter — the ladder
    ///         is still "zero discretion", it is just discretion-free ADAPTIVE
    ///         rather than discretion-free STATIC.
    ///
    ///         A static ladder cannot be correct for every collateral: the tier
    ///         must clear execution cost, and execution cost differs per asset
    ///         and over time. This is what makes one template instantiable
    ///         across tranches.
    function effectiveTiers() public view returns (uint256[] memory out) {
        uint256 floorTier = currentTierFloor();
        uint256 maxPremium = liqQueue.getQueue(trancheAsset).maxPremium;
        uint256 n = _tiers.length;
        out = new uint256[](n);
        // Floor above the queue ceiling ⇒ nothing is profitable; return an
        // all-zero ladder, which `elect` reads as "hold no bids".
        if (floorTier > maxPremium) return out;
        for (uint256 i = 0; i < n; i++) {
            uint256 t = _tiers[i];
            uint256 e = t < floorTier ? floorTier : t;
            out[i] = e > maxPremium ? maxPremium : e;
        }
    }

    /// @notice Minimum CDT the vault will accept for a sale valued at
    ///         `oracleValueCdt`. Priced off the LOWEST tier it bids, which is
    ///         the conservative choice: collateral won at a higher tier is
    ///         cheaper to us, so a floor set for the lowest tier can only
    ///         refuse sales that were marginal, never permit a losing one.
    ///
    /// @dev    `claimLiquidations` returns an AGGREGATE with no tier attribution
    ///         (LiqQueue.sol:1519), so a per-lot break-even is not recoverable
    ///         after claiming — the blended-conservative floor is what is
    ///         actually computable, and it is the safe direction.
    function saleFloorFor(uint256 oracleValueCdt) public view returns (uint256) {
        // value / (1 + P) with P in whole percent. `lowest == 0` (no profitable
        // tier) degenerates to a zero-slippage floor; `_attemptSale` skips the
        // sale entirely in that state rather than fight it.
        return Math.mulDiv(oracleValueCdt, 100, 100 + _lowestEffectiveTier());
    }

    /// @dev Lowest non-zero rung of the effective ladder; 0 when no tier is
    ///      profitable (all-zero ladder).
    function _lowestEffectiveTier() internal view returns (uint256 lowest) {
        uint256[] memory eff = effectiveTiers();
        for (uint256 i = 0; i < eff.length; i++) {
            if (eff[i] != 0 && (lowest == 0 || eff[i] < lowest)) lowest = eff[i];
        }
    }

    /// @dev Fold one realized observation into the EMA:
    ///      `ema = ema*(1-alpha) + observed*alpha`. Called after a successful
    ///      sale with the oracle-expected and actually-received CDT.
    ///      Over-performance (actual >= expected) records ZERO slippage rather
    ///      than a negative, so a favourable fill cannot drag the floor below
    ///      what execution really costs.
    function _observeSlippage(uint256 expectedCdt, uint256 actualCdt) internal {
        if (expectedCdt == 0) return;
        uint256 observed = actualCdt >= expectedCdt
            ? 0
            : Math.mulDiv(expectedCdt - actualCdt, WAD, expectedCdt);
        slippageEmaWad =
            Math.mulDiv(slippageEmaWad, WAD - slippageAlphaWad, WAD) + Math.mulDiv(observed, slippageAlphaWad, WAD);
        emit SlippageObserved(observed, slippageEmaWad, currentTierFloor());
    }

    /// @dev Record a sale that FAILED at the floor of tier `lowestTier`. The
    ///      revert proves `actual < value·100/(100+L)`: selling at L's
    ///      break-even did not clear, so tier L is unprofitable under current
    ///      conditions and the minimum profitable tier is ≥ L+1. That is an
    ///      exact implication of the revert — no oracle, no estimate — so it
    ///      ratchets the TIER directly instead of nudging the EMA.
    ///
    ///      This closes the bootstrap deadlock: previously the EMA only learned
    ///      from SUCCESSFUL sales, but the sale floor is derived from the EMA,
    ///      so a too-optimistic bootstrap made every sale fail and the estimate
    ///      never moved — permanently, in a contract with no owner. Each
    ///      failure now lifts the floor one tier; each success releases the
    ///      ratchet and hands control back to the EMA.
    function _recordFailedSale(uint256 lowestTier) internal {
        uint256 next = lowestTier + 1;
        // Cap one past MAX_PREMIUM: that value reads as "nothing profitable"
        // (`noProfitableTier`), and capping stops an unbounded climb.
        if (next > MAX_PREMIUM + 1) next = MAX_PREMIUM + 1;
        if (next > tierFloorRatchet) tierFloorRatchet = next;
        emit SaleFailedTierRatchet(lowestTier, tierFloorRatchet, currentTierFloor());
    }

    /// @dev Attempt to sell `amount` of won collateral for CDT under the
    ///      profitable-sale floor. Returns CDT received (0 ⇒ not sold; the
    ///      collateral stays held — never sold at a loss).
    ///
    ///      Three outcomes, each feeding the premium loop differently:
    ///        * quote reverts (oracle unsafe / token unconfigured): says NOTHING
    ///          about slippage — no sale, no observation, no ratchet;
    ///        * swap reverts below the floor: proves the lowest tier bid is
    ///          unprofitable — ratchet the tier floor (`_recordFailedSale`);
    ///        * swap clears: record REALIZED slippage in the EMA and release
    ///          the ratchet.
    function _attemptSale(uint256 amount) internal returns (uint256 cdtOut) {
        if (amount == 0) return 0;
        // A caller shaping gas so the inner swap OOGs while the outer frame
        // survives would forge a "slippage failure" and grief the ratchet
        // upward. Refuse to attempt without enough gas for any plausible swap.
        if (gasleft() < MIN_SALE_GAS) revert InsufficientGasForSale();

        uint256 lowest = _lowestEffectiveTier();
        // No profitable tier (ratchet or EMA past the queue ceiling): hold NO
        // BIDS, but keep attempting the sale of ALREADY-HELD collateral at the
        // ceiling tier's break-even. Two reasons, both load-bearing:
        //   1. the held collateral was paid for at <= maxPremium, so the
        //      ceiling break-even is the correct recovery floor for it;
        //   2. release-on-success is the ONLY exit from the parked state — a
        //      parked vault that also stopped SELLING could never observe the
        //      success that releases it, recreating one level up exactly the
        //      bootstrap deadlock the ratchet exists to break. (Caught by
        //      `test_premiumLoop_ratchetCapsAtQueueCeilingAndHolds`.)
        if (lowest == 0) {
            lowest = liqQueue.getQueue(trancheAsset).maxPremium;
            if (lowest == 0) return 0; // no queue at all — nothing to price against
        }

        address ct = liqQueue.collateralToken(trancheAsset);
        uint256 expected;
        try sellRouter.expectedCdtFor(ct, amount) returns (uint256 e) {
            expected = e;
        } catch {
            return 0;
        }
        if (expected == 0) return 0;

        uint256 saleFloor = Math.mulDiv(expected, 100, 100 + lowest);
        IERC20(ct).forceApprove(address(sellRouter), amount);
        try sellRouter.sellToCdtFrom(ct, amount, saleFloor) returns (uint256 out) {
            // DUST sales complete (the wei of collateral is disposed of) but
            // are NOT premium-loop evidence: below MIN_EMA_SAMPLE the floor
            // rounds to nothing and the "observed slippage" is arithmetic
            // noise, not information. They neither feed the EMA nor release
            // the ratchet — so a donated wei can neither poison the estimate
            // in either direction nor un-park a legitimately parked vault.
            if (expected >= MIN_EMA_SAMPLE) {
                tierFloorRatchet = 0; // success hands control back to the EMA
                _observeSlippage(expected, out);
            }
            emit CollateralSold(amount, out, saleFloor);
            cdtOut = out;
        } catch {
            IERC20(ct).forceApprove(address(sellRouter), 0);
            // Same evidence bar for failures: a dust sale reverting proves
            // nothing about execution cost. (Non-slippage reverts — paused
            // pool, missing balance — DO ratchet; accepted: the direction is
            // conservative (refuse to bid), and one clearing sale heals it.
            // The production caller MUST hold the reentrancy guard.)
            if (expected >= MIN_EMA_SAMPLE) _recordFailedSale(lowest);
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

    function trancheShares() external view returns (uint256) {
        return transmuter.userTranches(address(this), trancheAsset, junior);
    }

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

        emit RedeemedAsComposition(_msgSender(), receiver, owner_, shares, cdtOut, pairedOut);
    }

    // =================================================================
    // Compound crank + frozen-split claims
    // =================================================================

    /// @notice PERMISSIONLESS. Claim this vault's liquidation winnings from the
    ///         queue and convert them: on a clearing sale the CDT (net of the
    ///         crank fee) compounds straight back into the tranche; when even
    ///         the queue's ceiling tier cannot clear execution cost (parked),
    ///         the collateral accrues to the CURRENT holders at a frozen
    ///         per-share split instead. In between (profitable tiers exist but
    ///         this sale failed) it simply holds — the failure already lifted
    ///         the tier floor, so a following crank retries higher.
    ///
    ///         FEE: `crankFeeBps` of the ESTIMATED GAIN — `moved·P/(100+P)`,
    ///         the premium share of the value moved, priced at the LOWEST tier
    ///         bid (underestimates for higher-tier lots ⇒ errs against the
    ///         cranker). Paid in CDT when compounding, in collateral when
    ///         accruing ("pay even if it fails" — accrual is real state
    ///         advance), and NOT AT ALL on a no-op retry: paying on bare
    ///         failure would let a bot bleed the vault by spam-cranking
    ///         through a bad-liquidity window.
    function compound() external nonReentrant returns (uint256 compounded, uint256 feePaid) {
        // Claim whatever the queue owes; swallow "nothing owed".
        try liqQueue.claimLiquidations(trancheAsset, new uint256[](0)) {} catch {}

        IERC20 ct = IERC20(liqQueue.collateralToken(trancheAsset));
        uint256 freeBal = ct.balanceOf(address(this)) - totalPendingCollateral;
        if (freeBal == 0) return (0, 0);

        // Premium estimate for the fee basis, captured BEFORE the sale mutates
        // the ratchet/EMA. Parked ⇒ ceiling tier (same as the sale floor).
        uint256 pTier = _lowestEffectiveTier();
        if (pTier == 0) pTier = liqQueue.getQueue(trancheAsset).maxPremium;

        uint256 cdtOut = _attemptSale(freeBal);
        if (cdtOut > 0) {
            uint256 fee = Math.mulDiv(Math.mulDiv(cdtOut, pTier, 100 + pTier), crankFeeBps, 10_000);
            if (fee > 0) cdt.safeTransfer(msg.sender, fee);
            uint256 net = cdtOut - fee;
            idleLedger += net;
            _enterTranche(net); // compound!
            emit Compounded(net, fee, msg.sender);
            return (net, fee);
        }

        if (noProfitableTier() && totalSupply() > 0) {
            // Hopeless at current conditions: freeze the split for the holders
            // of record so the value is not hostage to a market that will not
            // clear. Their claims convert individually later (`claimPending`).
            uint256 fee = Math.mulDiv(Math.mulDiv(freeBal, pTier, 100 + pTier), crankFeeBps, 10_000);
            if (fee > 0) ct.safeTransfer(msg.sender, fee);
            uint256 amt = freeBal - fee;
            accClaimPerShareWad += Math.mulDiv(amt, WAD, totalSupply());
            totalPendingCollateral += amt;
            emit CollateralAccrued(amt, fee, accClaimPerShareWad, msg.sender);
            return (0, fee);
        }
        // else: held — the ratchet advanced inside `_attemptSale`; no fee.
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
