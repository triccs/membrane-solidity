// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ERC4626} from "@openzeppelin/contracts/token/ERC20/extensions/ERC4626.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC4626} from "@openzeppelin/contracts/interfaces/IERC4626.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {AlignedVaultBase} from "./AlignedVaultBase.sol";
import {IVenueVault} from "../interfaces/IVenueVault.sol";
import {ICuratorRegistry} from "../interfaces/ICuratorRegistry.sol";
import {ITransmuterDrawTracker} from "../interfaces/ITransmuterDrawTracker.sol";

/// @dev Local extension seam: the vault needs the registry's *declared*
///      payment rate (WAD) to compute `settleProtocolPayment`. The committed
///      `ICuratorRegistry` exposes the `declareRate` setter and the trailing
///      `realizedRate` view, but NOT a getter for the current declared rate.
///      We read it through this minimal local interface so this module stays
///      self-contained (M1 owns `ICuratorRegistry`; this file must not edit
///      it). The M1 CuratorRegistry is expected to expose `declaredRate` —
///      SEAM ASSUMPTION, flagged in the module report.
interface ICuratorRegistryDeclaredRate {
    function declaredRate(address vault) external view returns (uint256 rateWad);
}

/// @dev Minimal seam to the Transmuter's PUBLIC transmute path (M2 residual,
///      OWNER RULING 2026-07-21). The vault's `drawTracker` address IS the
///      Transmuter (contracts/Transmuter.sol:1555). A non-CDT vault force-
///      converts its deposit-asset protocol payment into CDT here before
///      hand-off; `cdtIn=false` is the open (paired→CDT) direction and carries
///      the HP-13 utilization fee, which reduces the received CDT — the
///      intended "reduced margin" penalty for paying in a non-CDT asset.
interface ITransmuteSwap {
    function transmute(bool cdtIn, uint256 amount, address recipient)
        external
        returns (uint256 received, uint256 fee);
}

/// @dev The redemption engine declares the asset the lane serves (USDC). The
///      vault reads it from the verified engine caller so redemptions always
///      settle in USDC regardless of the vault's own deposit asset (G9).
interface IRedemptionServedAsset {
    function servedAsset() external view returns (address);
}

/// @title  VenueVault
// was CuratorVault — renamed in the wrapped-family consolidation (S3, doc §6);
// the first ALIGNED family template. As of S4 the alignment machinery (honest
// time-weighted skin, the L3 realized-loss bridge, the Gearbox fee-first-loss
// buffer G, the curator-fee declare flow, the affiliate leg, and the settle-time
// award) lives in `AlignedVaultBase`; this contract is the VENUE-specific layer
// only — venue whitelist/rotation, the declaredRate protocol-payment split,
// redemption plumbing, the CDT buffer, and the idle ledger.
/// @notice ERC-4626 curator vault over protocol venue wrappers (existing
///         DeploymentVault instances), keyed by venue ADDRESS. Reimplements
///         the adopted MetaMorpho shapes (docs/CURATOR-LAYER-MAPPING.md) from
///         their SHAPE descriptions only — no GPL code copied. PORT-ONLY.
///
///         Implements IVenueVault. Design anchors (honey-pot memo IDs):
///         - HP-11: CDT buffer (instance target fraction), serves CDT-side
///           obligations; redemption output tops it up.
///         - HP-30/34: standardized on-chain profit tracker — realized-gain
///           snapshot (zeroFloorSub), no charge on loss.
///         - HP-38c: settleProtocolPayment is PERMISSIONLESS.
///         - HP-3:  serveRedemption = in-place swap, position not closed.
///
///         Non-transferable shares + virtual-shares inflation defense are
///         enforced by `AlignedVaultBase`. Split-direction rounding: the
///         inherited OZ ERC-4626 conversions round against the caller on every
///         money path (deposit → shares floor, withdraw → shares ceil, etc.).
contract VenueVault is AlignedVaultBase, IVenueVault {
    using SafeERC20 for IERC20;
    using Math for uint256;

    // =================================================================
    // Constants (port-immutable, venue-specific)
    // =================================================================

    /// @dev v1 iterable-set bound for BOTH queues (MetaMorpho uses 30; we
    ///      start conservative and re-measure per HP-54).
    uint256 internal constant MAX_QUEUE_LENGTH = 10;

    /// @dev Timelock duration bounds (the instance `timelock` is a
    ///      constructor param clamped to this window).
    uint256 internal constant MIN_TIMELOCK = 1 days;
    uint256 internal constant MAX_TIMELOCK = 2 weeks;

    // =================================================================
    // Immutable wiring (venue-specific)
    // =================================================================

    /// @notice Protocol CDT token (buffer denomination). Equals `asset()` for
    ///         a CDT-deposit instance.
    IERC20 public immutable cdt;

    /// @notice Per-vault transmuter draw/retire budget seam (HP-23). Used by
    ///         `rebalanceBuffer` on USDC instances. Immutable.
    ITransmuterDrawTracker public immutable drawTracker;

    /// @notice Protocol-payment sink. Payments are settled in CDT here (owner
    ///         ruling 2026-07-21): a non-CDT instance force-converts via the
    ///         public transmute path before hand-off (see
    ///         `settleProtocolPayment`). Immutable.
    address public immutable revenueDistributor;

    /// @notice Instance timelock for venue-cap RAISES. Immutable, clamped to
    ///         [MIN_TIMELOCK, MAX_TIMELOCK].
    uint256 public immutable timelock;

    // =================================================================
    // Role square residue (guardian / allocator; owner + curator in base)
    // =================================================================

    address public guardian;
    mapping(address => bool) public isAllocator;

    // =================================================================
    // Queues + caps (MetaMorpho shapes over venue addresses)
    // =================================================================

    /// @notice Deposit routing preference (walked head→tail on supply).
    address[] public override supplyQueue;
    /// @notice Canonical position set; `totalAssets` sums over it. Superset
    ///          invariant enforced by `updateWithdrawQueue`.
    address[] public override withdrawQueue;
    /// @notice Per-venue AUM cap, deposit-asset units. 0 ⇒ venue disabled.
    mapping(address => uint256) public override venueCap;

    /// @notice Pending (timelocked) cap RAISE per venue.
    mapping(address => PendingUint192) public pendingCap;
    /// @dev Membership flag so a venue is added to `withdrawQueue` exactly
    ///      once, on its first nonzero cap.
    mapping(address => bool) internal _inWithdrawQueue;

    // =================================================================
    // Ledgers (venue-specific)
    // =================================================================

    /// @notice Idle deposit-asset held by the vault (NEVER `balanceOf` —
    ///         donations stay inert to the exchange rate). This is the venue's
    ///         "backing" ledger (base `_creditBacking`/`_debitBacking`).
    uint256 public idleLedger;
    /// @notice CDT buffer (HP-11), CDT units. Valued 1:1 in `totalAssets`
    ///         (peg-book convention, matches DeploymentVaultBase).
    uint256 public cdtBufferLedger;

    /// @notice Buffer target as a fraction of totalAssets (WAD). Instance
    ///         parameter (HP-11), priced by deposit competition.
    uint256 public override bufferTargetWad;

    // =================================================================
    // Events (venue-specific)
    // =================================================================

    event GuardianSet(address indexed guardian);
    event AllocatorSet(address indexed allocator, bool enabled);
    event SupplyQueueSet(address indexed caller, address[] queue);
    event WithdrawQueueSet(address indexed caller, address[] queue);
    event CapSet(address indexed venue, uint256 cap);
    event PendingCapSubmitted(address indexed venue, uint256 cap, uint64 validAt);
    event PendingCapRevoked(address indexed venue);
    event Reallocated(address indexed caller, uint256 totalWithdrawn, uint256 totalSupplied);
    event ProtocolPaymentSettled(uint256 gain, uint256 paid);
    event RedemptionServed(address indexed lender, uint256 usdcServed, uint256 cdtIn);
    event BufferRebalanced(uint256 movedCdt, uint256 deployed);
    event BufferTargetSet(uint256 targetWad);

    // =================================================================
    // Errors — the family-shared role/transfer/fee errors are DECLARED here (so
    // `VenueVault.<Error>.selector` resolves) and raised through the base's
    // virtual seams; the rest are venue-specific.
    // =================================================================

    error NotOwner();
    error NotCurator();
    error SharesNotTransferable();
    error CuratorFeeTooHigh();
    error NotAllocator();
    error NotGuardianOrCurator();
    error NotRedemptionEngine();
    error HeldLedgerMismatch(uint256 held, uint256 tracked);
    error ReceiverMustBeSender();
    error TimelockOutOfBounds();
    error MaxQueueLengthExceeded();
    error UnknownVenue(address venue);
    error ZeroCapVenue(address venue);
    error DuplicateVenue(address venue);
    error MissingVenue(address venue);
    error NoPendingCap(address venue);
    error TimelockNotElapsed();
    error AlreadySet();
    error ReallocationNotNetZero(uint256 withdrawn, uint256 supplied);
    error BufferTargetTooHigh();

    // =================================================================
    // Modifiers — role auth (base seams) + venue-specific
    // =================================================================

    modifier onlyOwner() override {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    modifier onlyCurator() override {
        if (msg.sender != curator && msg.sender != owner) revert NotCurator();
        _;
    }

    modifier onlyAllocator() {
        if (!isAllocator[msg.sender] && msg.sender != curator && msg.sender != owner) {
            revert NotAllocator();
        }
        _;
    }

    modifier onlyRedemptionEngine() {
        // G1: the engine is read from the registry (single source of truth), so
        // every listed vault is redemption-wired by construction — no per-vault
        // setter to forget, no way to opt out of redemption/slashing.
        address engine = registry.redemptionEngine();
        if (msg.sender != engine || engine == address(0)) {
            revert NotRedemptionEngine();
        }
        _;
    }

    // =================================================================
    // Constructor
    // =================================================================

    struct CoreParams {
        address owner;
        address asset; // CDT or USDC
        string name;
        string symbol;
        address cdt;
        address registry;
        address drawTracker;
        address revenueDistributor;
        uint256 timelock;
        uint256 bufferTargetWad;
    }

    constructor(CoreParams memory p)
        AlignedVaultBase(p.owner, IERC20(p.asset), p.name, p.symbol, p.registry)
    {
        if (p.cdt == address(0) || p.revenueDistributor == address(0)) revert ZeroAddress();
        // USDC instances need the draw-tracker seam for buffer re-conversion.
        if (p.asset != p.cdt && p.drawTracker == address(0)) revert ZeroAddress();
        if (p.timelock < MIN_TIMELOCK || p.timelock > MAX_TIMELOCK) revert TimelockOutOfBounds();
        if (p.bufferTargetWad > WAD) revert BufferTargetTooHigh();

        cdt = IERC20(p.cdt);
        drawTracker = ITransmuterDrawTracker(p.drawTracker);
        revenueDistributor = p.revenueDistributor;
        timelock = p.timelock;
        bufferTargetWad = p.bufferTargetWad;

        emit BufferTargetSet(p.bufferTargetWad);
    }

    // =================================================================
    // Template seam implementations (base hooks)
    // =================================================================

    /// @dev Non-transferable shares (house rule). Mint/burn (one side zero) pass.
    function _guardTransfer(address from, address to) internal pure override {
        if (from != address(0) && to != address(0)) revert SharesNotTransferable();
    }

    /// @dev Block the ERC-20 allowance/transferFrom entrypoints outright.
    function approve(address, uint256) public pure override(ERC20, IERC20) returns (bool) {
        revert SharesNotTransferable();
    }

    function transferFrom(address, address, uint256)
        public
        pure
        override(ERC20, IERC20)
        returns (bool)
    {
        revert SharesNotTransferable();
    }

    /// @dev Fee-cap guard (base seam): a declared WAD share may not exceed WAD.
    function _requireFeeWithinCap(uint256 wad) internal pure override {
        if (wad > WAD) revert CuratorFeeTooHigh();
    }

    function _managedTVL() internal view override returns (uint256) {
        return totalAssets();
    }

    function _creditBacking(uint256 amount) internal override {
        idleLedger += amount;
    }

    function _debitBacking(uint256 amount) internal override {
        idleLedger -= amount;
    }

    /// @dev Exploit tripwire (state-vs-balance, owner requirement): the vault's
    ///      real held balances must always cover its instant-liquidity ledgers.
    ///      A drain that bypasses a ledger trips this immediately. `>=` tolerates
    ///      donations and venue-deployed capital (not held here). Called as the
    ///      last line of every path that moves idle asset or the CDT buffer.
    function _checkBacking() internal view override {
        uint256 cdtHeld = cdt.balanceOf(address(this));
        if (cdtHeld < cdtBufferLedger) revert HeldLedgerMismatch(cdtHeld, cdtBufferLedger);
        uint256 assetHeld = IERC20(asset()).balanceOf(address(this));
        if (assetHeld < idleLedger) revert HeldLedgerMismatch(assetHeld, idleLedger);
    }

    // =================================================================
    // totalAssets = idle + CDT buffer (1:1) + Σ venue positions
    // =================================================================

    /// @notice Sums venue positions over the withdrawQueue (canonical set)
    ///         using plain 4626 `convertToAssets(balanceOf)` per wrapper, plus
    ///         idle and the CDT buffer (peg-book 1:1). A wrapper whose view
    ///         reverts contributes 0 (conservative — never over-states).
    function totalAssets() public view override(ERC4626) returns (uint256) {
        uint256 sum = idleLedger + cdtBufferLedger;
        uint256 len = withdrawQueue.length;
        for (uint256 i = 0; i < len; i++) {
            sum += _venueAssets(withdrawQueue[i]);
        }
        return sum;
    }

    // =================================================================
    // Deposit / withdraw with queue walks + ledger accounting
    // =================================================================

    /// @dev Pulls assets + mints (super), credits idle, lifts the principal
    ///      baseline (deposits are not curator gains), then walks supplyQueue.
    function _deposit(address caller, address receiver, uint256 assets, uint256 shares)
        internal
        override
        nonReentrant
    {
        if (receiver != caller) revert ReceiverMustBeSender();
        super._deposit(caller, receiver, assets, shares);
        idleLedger += assets;
        _baselineAdd(assets);
        _supplyToQueue(assets);
        _checkBacking();
    }

    /// @dev Gathers liquidity into idle (idle first, then withdrawQueue),
    ///      burns + transfers (super), debits idle, lowers the principal
    ///      baseline (withdrawals are not curator losses).
    function _withdraw(
        address caller,
        address receiver,
        address owner_,
        uint256 assets,
        uint256 shares
    ) internal override nonReentrant {
        if (receiver != caller || owner_ != caller) revert ReceiverMustBeSender();
        _pullForWithdraw(assets);
        super._withdraw(caller, receiver, owner_, assets, shares);
        idleLedger -= assets;
        _baselineSub(assets);
        _checkBacking();
    }

    /// @notice Bound to REAL instant liquidity (idle + venue maxWithdraw,
    ///         plus the CDT buffer on a CDT instance) so a request never
    ///         burns more shares than the vault can serve (DeploymentVaultBase
    ///         H11 precedent).
    function maxWithdraw(address owner_) public view override(ERC4626) returns (uint256) {
        uint256 claim = convertToAssets(balanceOf(owner_));
        uint256 liquid = _instantLiquidity();
        return claim < liquid ? claim : liquid;
    }

    function maxRedeem(address owner_) public view override(ERC4626) returns (uint256) {
        uint256 bal = balanceOf(owner_);
        uint256 maxA = maxWithdraw(owner_);
        uint256 claim = convertToAssets(bal);
        if (claim <= maxA) return bal;
        return convertToShares(maxA);
    }

    // =================================================================
    // Reallocate (allocator; net-zero invariant)
    // =================================================================

    struct Reallocation {
        address venue;
        uint256 targetAssets; // desired position value, deposit-asset units
    }

    /// @notice Move assets between venues toward target balances. Withdrawals
    ///         run first (crediting idle), then supplies (debiting idle). The
    ///         NET-ZERO invariant (`totalWithdrawn == totalSupplied`) means a
    ///         reallocation can never net-extract vault assets.
    function reallocate(Reallocation[] calldata allocations) external onlyAllocator nonReentrant {
        uint256 totalWithdrawn;
        uint256 totalSupplied;

        // Pass 1: withdrawals (target < current).
        for (uint256 i = 0; i < allocations.length; i++) {
            address venue = allocations[i].venue;
            if (venueCap[venue] == 0 && !_inWithdrawQueue[venue]) revert UnknownVenue(venue);
            uint256 current = _venueAssets(venue);
            uint256 target = allocations[i].targetAssets;
            if (target < current) {
                uint256 got = _withdrawFromVenue(venue, current - target);
                idleLedger += got;
                totalWithdrawn += got;
            }
        }

        // Pass 2: supplies (target > current), capped by the venue cap.
        for (uint256 i = 0; i < allocations.length; i++) {
            address venue = allocations[i].venue;
            uint256 current = _venueAssets(venue);
            uint256 target = allocations[i].targetAssets;
            if (target > current) {
                uint256 want = target - current;
                uint256 cap = venueCap[venue];
                uint256 headroom = cap > current ? cap - current : 0;
                if (want > headroom) want = headroom;
                if (want > idleLedger) want = idleLedger;
                uint256 supplied = _supplyToVenue(venue, want);
                idleLedger -= supplied;
                totalSupplied += supplied;
            }
        }

        if (totalWithdrawn != totalSupplied) {
            revert ReallocationNotNetZero(totalWithdrawn, totalSupplied);
        }
        emit Reallocated(msg.sender, totalWithdrawn, totalSupplied);
        _checkBacking();
    }

    // =================================================================
    // Protocol payment (HP-30/34/38c) — venue leg; curator leg in base
    // =================================================================

    /// @notice PERMISSIONLESS. Realize gains since the last snapshot and pay
    ///         `declaredRate × realizedGain` to the RevenueDistributor, then
    ///         `registry.settlePayment`. No-op (returns 0) on zero/negative
    ///         gain (zeroFloorSub: no charge on loss; losses still liquidate).
    ///
    ///         PAYMENT MUST BE CDT (OWNER RULING 2026-07-21). The registry
    ///         ledger is CDT-value WAD, so the payment is denominated in CDT:
    ///         - CDT-denominated instance (`asset()==cdt`): the gathered payment
    ///           IS CDT — transfer + `settlePayment` directly, no conversion.
    ///         - Non-CDT instance: force-convert the gathered deposit-asset
    ///           payment → CDT via the Transmuter's PUBLIC `transmute` path.
    ///           The HP-13 utilization fee reduces the received CDT — INTENDED.
    ///         The realized-loss branch and the curator/affiliate/buffer/award
    ///         leg are the family-generic machinery in `AlignedVaultBase`
    ///         (`_handleRealizedLoss`, `_settleCuratorLeg`). Returns the CDT
    ///         actually recorded.
    function settleProtocolPayment() external nonReentrant returns (uint256 paidCdt) {
        _applyPendingCuratorFee();
        uint256 ta = _managedTVL();
        // Realized principal loss materializes when the settle snapshot falls
        // below the refAssets — the loss floor while underwater, else the
        // HP-30/34 baseline (never lowered). Only loss BELOW the floor is new.
        // The loss bridge (S3, doc §4 P1) lives in the base.
        if (ta < lastSettledAssets) {
            uint256 floor_ = lossFloorAssets;
            uint256 refAssets =
                floor_ != 0 && floor_ < lastSettledAssets ? floor_ : lastSettledAssets;
            if (ta < refAssets) _handleRealizedLoss(ta, refAssets);
            return 0;
        }
        uint256 gain = ta - lastSettledAssets;
        if (gain == 0) return 0;

        uint256 rate = ICuratorRegistryDeclaredRate(address(registry)).declaredRate(address(this));
        uint256 protocolPay = gain.mulDiv(rate, WAD);
        // HP-2 three-way split: the curator's declared cut of the SAME realized
        // gain, capped so protocol + curator never exceed it. The residual
        // stays in the vault backing share price — the user cut. An unset
        // curator earns nothing rather than bricking this permissionless settle.
        uint256 curatorPay = curator == address(0) ? 0 : gain.mulDiv(curatorFeeWad, WAD);
        if (curatorPay > gain - protocolPay) curatorPay = gain - protocolPay;
        if (protocolPay == 0 && curatorPay == 0) {
            // Nothing owed: the gain is now recognized. Recovery above the HWM
            // also retires any recognized-loss floor.
            lastSettledAssets = ta;
            delete lossFloorAssets;
            return 0;
        }

        // Gather both legs into idle (realized ⇒ withdrawable). Partial if
        // instant liquidity is short — PROTOCOL FIRST: the ranking teeth
        // (HP-38c) are never shorted in favor of curator comp.
        _pullForWithdraw(protocolPay + curatorPay);
        uint256 avail =
            protocolPay + curatorPay < idleLedger ? protocolPay + curatorPay : idleLedger;
        uint256 actual = protocolPay < avail ? protocolPay : avail;
        uint256 curatorActual = avail - actual;

        if (actual > 0) {
            idleLedger -= actual;
            if (_isCdtVault()) {
                // The gathered asset IS CDT — the registry pulls it and records
                // exactly what moved (atomic pay+record).
                cdt.forceApprove(address(registry), actual);
                registry.settlePayment(actual);
                paidCdt = actual;
            } else {
                // Force-convert deposit-asset → CDT (public transmute path).
                IERC20 a = IERC20(asset());
                a.forceApprove(address(drawTracker), actual);
                (uint256 cdtReceived,) =
                    ITransmuteSwap(address(drawTracker)).transmute(false, actual, address(this));
                a.forceApprove(address(drawTracker), 0);
                cdt.forceApprove(address(registry), cdtReceived);
                registry.settlePayment(cdtReceived);
                paidCdt = cdtReceived;
            }
        }

        // Curator comp is paid in the DEPOSIT asset, un-converted and un-ranked
        // (HP-35b): only the protocol leg above touches the transmuter and the
        // ranking ledger. The affiliate leg, sacrifice toggle, fee-first-loss
        // buffer (G), and the honest-skin award all live in the base.
        if (curatorActual > 0) _settleCuratorLeg(curatorActual, ta, gain);

        lastSettledAssets = _managedTVL();
        delete lossFloorAssets; // gain settle == recovered above the HWM
        emit ProtocolPaymentSettled(gain, paidCdt);
        _checkBacking();
    }

    /// @notice Curator-facing wrapper for the registry's protocol-rate
    ///         declaration. Without this a plain VenueVault could never call
    ///         `declareRate` (registry auth is `msg.sender == vault`), so
    ///         `declaredRate` sat at 0 forever. The registry's own 7-day gate
    ///         still applies.
    function declareProtocolRate(uint256 rateWad) external onlyCurator {
        registry.declareRate(address(this), rateWad);
    }

    /// @notice VIEW ONLY, for UIs — NEVER used internally for ranking.
    function pendingProtocolPayment() external view override returns (uint256) {
        uint256 gain = _zeroFloorSub(totalAssets(), lastSettledAssets);
        if (gain == 0) return 0;
        uint256 rate = ICuratorRegistryDeclaredRate(address(registry)).declaredRate(address(this));
        return gain.mulDiv(rate, WAD);
    }

    // =================================================================
    // Redemption hook (HP-3, engine-only)
    // =================================================================

    /// @notice In-place swap (position NOT closed): the vault delivers USDC to
    ///         `lender` and keeps the matching CDT (buffer top-up, HP-3). The
    ///         lane always settles in USDC (G9). Only the CDT matching the USDC
    ///         actually served is pulled (G2). Auth: registry-sourced engine.
    function serveRedemption(uint256 usdcRequested, uint256 cdtIn, address lender)
        external
        override
        onlyRedemptionEngine
        nonReentrant
        returns (uint256 usdcServed)
    {
        // The engine (already verified as the caller) declares the served asset.
        address usdc = IRedemptionServedAsset(msg.sender).servedAsset();

        // G9: deliver USDC.
        if (asset() == usdc) {
            _pullForWithdraw(usdcRequested);
            usdcServed = usdcRequested < idleLedger ? usdcRequested : idleLedger;
            if (usdcServed > 0) idleLedger -= usdcServed;
        } else {
            uint256 bal = IERC20(usdc).balanceOf(address(this));
            usdcServed = usdcRequested < bal ? usdcRequested : bal;
        }

        // G2: pull ONLY the CDT matching what we served (1:1 at peg). Never the
        // full cdtIn — that is the leak an under-serving vault used to keep.
        uint256 cdtKeep = usdcServed < cdtIn ? usdcServed : cdtIn;
        if (cdtKeep > 0) {
            cdt.safeTransferFrom(msg.sender, address(this), cdtKeep);
            cdtBufferLedger += cdtKeep;
        }
        if (usdcServed > 0) IERC20(usdc).safeTransfer(lender, usdcServed);

        // Profit-neutral baseline only when USDC is the accounted asset (a USDC
        // vault): CDT in (buffer) vs asset out. For a non-USDC vault both legs
        // are non-asset tokens, so totalAssets() is untouched. cdtKeep ==
        // usdcServed at peg ⇒ neutral either way.
        if (asset() == usdc) {
            if (cdtKeep >= usdcServed) {
                _baselineAdd(cdtKeep - usdcServed);
            } else {
                _baselineSub(usdcServed - cdtKeep);
            }
        }

        emit RedemptionServed(lender, usdcServed, cdtKeep);
        _checkBacking();
    }

    /// @notice Instantly-serveable deposit-asset (buffer-adjacent + venue
    ///         instant liquidity) — HP-39 queryable capacity.
    function instantLiquidity() external view override returns (uint256) {
        return _instantLiquidity();
    }

    // =================================================================
    // Buffer (HP-11)
    // =================================================================

    function bufferBalance() external view override returns (uint256) {
        return cdtBufferLedger;
    }

    /// @notice PERMISSIONLESS crank. When the CDT buffer is ABOVE target, push
    ///         the excess DOWN into venues:
    ///         - CDT instance: deposit the excess CDT straight into venues via
    ///           the supply walk (no conversion needed).
    ///         - USDC instance: convert excess CDT → deposit-asset via the draw
    ///           tracker (CDT→USDC is the DRAW direction, HP-23 budget), then
    ///           deploy. Below-target top-UP is intentionally NOT done in v1.
    function rebalanceBuffer() external override nonReentrant {
        uint256 targetAbs = totalAssets().mulDiv(bufferTargetWad, WAD);
        if (cdtBufferLedger <= targetAbs) return;
        uint256 excess = cdtBufferLedger - targetAbs;

        if (_isCdtVault()) {
            cdtBufferLedger -= excess;
            idleLedger += excess;
            uint256 deployed = _supplyToQueue(excess);
            emit BufferRebalanced(excess, deployed);
            _checkBacking();
            return;
        }

        // USDC instance: CDT→deposit-asset via the draw tracker.
        cdt.forceApprove(address(drawTracker), excess);
        uint256 usdcOut;
        try drawTracker.drawForVault(excess) returns (uint256 out) {
            usdcOut = out;
        } catch {
            cdt.forceApprove(address(drawTracker), 0);
            return;
        }
        cdtBufferLedger -= excess;
        // The swap's book delta (usdcOut vs excess CDT at 1:1) shifts the
        // baseline so the conversion is not mischarged as gain/loss.
        if (usdcOut >= excess) {
            _baselineAdd(usdcOut - excess);
        } else {
            _baselineSub(excess - usdcOut);
        }
        idleLedger += usdcOut;
        uint256 dep = _supplyToQueue(usdcOut);
        emit BufferRebalanced(excess, dep);
        _checkBacking();
    }

    // =================================================================
    // Venue cap management (curator; timelocked RAISE, immediate lower)
    // =================================================================

    /// @notice Curator: set a venue cap. Lowering (or first setting from 0 to a
    ///         lower-or-equal value) is IMMEDIATE; RAISING is timelocked via
    ///         `pendingCap` + `acceptCap`.
    function submitCap(address venue, uint256 newCap) external onlyCurator {
        if (venue == address(0)) revert ZeroAddress();
        uint256 current = venueCap[venue];
        if (newCap <= current) {
            // Immediate lower (guardian-safe direction).
            _setCap(venue, newCap);
            delete pendingCap[venue];
        } else {
            uint64 validAt = uint64(block.timestamp + timelock);
            pendingCap[venue] = PendingUint192({value: uint192(newCap), validAt: validAt});
            emit PendingCapSubmitted(venue, newCap, validAt);
        }
    }

    /// @notice PERMISSIONLESS: apply a pending cap raise once its timelock has
    ///         elapsed.
    function acceptCap(address venue) external {
        PendingUint192 memory p = pendingCap[venue];
        if (p.validAt == 0) revert NoPendingCap(venue);
        if (block.timestamp < p.validAt) revert TimelockNotElapsed();
        _setCap(venue, p.value);
        delete pendingCap[venue];
    }

    /// @notice Guardian (or curator): revoke a pending cap raise. Revoke-only —
    ///         the guardian can never move funds or raise a cap.
    function revokePendingCap(address venue) external {
        if (msg.sender != guardian && msg.sender != curator && msg.sender != owner) {
            revert NotGuardianOrCurator();
        }
        if (pendingCap[venue].validAt == 0) revert NoPendingCap(venue);
        delete pendingCap[venue];
        emit PendingCapRevoked(venue);
    }

    function _setCap(address venue, uint256 newCap) internal {
        venueCap[venue] = newCap;
        if (newCap > 0 && !_inWithdrawQueue[venue]) {
            if (withdrawQueue.length >= MAX_QUEUE_LENGTH) revert MaxQueueLengthExceeded();
            withdrawQueue.push(venue);
            _inWithdrawQueue[venue] = true;
        }
        emit CapSet(venue, newCap);
    }

    // =================================================================
    // Queue management (allocator)
    // =================================================================

    /// @notice Set the supply routing queue. Every entry must have a nonzero
    ///         cap; length bounded by MAX_QUEUE_LENGTH.
    function setSupplyQueue(address[] calldata newQueue) external onlyAllocator {
        if (newQueue.length > MAX_QUEUE_LENGTH) revert MaxQueueLengthExceeded();
        for (uint256 i = 0; i < newQueue.length; i++) {
            if (venueCap[newQueue[i]] == 0) revert ZeroCapVenue(newQueue[i]);
        }
        supplyQueue = newQueue;
        emit SupplyQueueSet(msg.sender, newQueue);
    }

    /// @notice Reorder / prune the withdraw queue via an index permutation of
    ///         the current queue. SUPERSET INVARIANT: every current venue must
    ///         survive UNLESS it has cap==0 AND zero vault position (only fully
    ///         retired venues may be dropped). No duplicates.
    function updateWithdrawQueue(uint256[] calldata indexes) external onlyAllocator {
        uint256 oldLen = withdrawQueue.length;
        if (indexes.length > oldLen) revert MaxQueueLengthExceeded();

        bool[] memory seen = new bool[](oldLen);
        address[] memory newQueue = new address[](indexes.length);

        for (uint256 i = 0; i < indexes.length; i++) {
            uint256 idx = indexes[i];
            if (idx >= oldLen) revert UnknownVenue(address(0));
            if (seen[idx]) revert DuplicateVenue(withdrawQueue[idx]);
            seen[idx] = true;
            newQueue[i] = withdrawQueue[idx];
        }

        // Any dropped venue must be fully retired (cap==0 AND zero position).
        for (uint256 i = 0; i < oldLen; i++) {
            if (seen[i]) continue;
            address venue = withdrawQueue[i];
            if (venueCap[venue] != 0 || _venueAssets(venue) != 0) revert MissingVenue(venue);
            _inWithdrawQueue[venue] = false;
        }

        withdrawQueue = newQueue;
        emit WithdrawQueueSet(msg.sender, newQueue);
    }

    // =================================================================
    // Role administration (venue roles; owner/curator in base)
    // =================================================================

    function setGuardian(address newGuardian) external onlyOwner {
        guardian = newGuardian;
        emit GuardianSet(newGuardian);
    }

    function setIsAllocator(address allocator, bool enabled) external onlyOwner {
        isAllocator[allocator] = enabled;
        emit AllocatorSet(allocator, enabled);
    }

    function setBufferTargetWad(uint256 newTargetWad) external onlyCurator {
        if (newTargetWad > WAD) revert BufferTargetTooHigh();
        bufferTargetWad = newTargetWad;
        emit BufferTargetSet(newTargetWad);
    }

    // =================================================================
    // Internal helpers (venue-specific)
    // =================================================================

    function _isCdtVault() internal view returns (bool) {
        return asset() == address(cdt);
    }

    /// @dev Walk supplyQueue depositing min(headroom, remaining) into each
    ///      venue; try/catch skip a reverting/banned venue. Returns the total
    ///      deployed (idle is debited by exactly this).
    function _supplyToQueue(uint256 assets) internal returns (uint256 deployed) {
        uint256 remaining = assets < idleLedger ? assets : idleLedger;
        uint256 len = supplyQueue.length;
        for (uint256 i = 0; i < len && remaining > 0; i++) {
            address venue = supplyQueue[i];
            uint256 cap = venueCap[venue];
            if (cap == 0) continue;
            uint256 current = _venueAssets(venue);
            if (current >= cap) continue;
            uint256 headroom = cap - current;
            uint256 amt = remaining < headroom ? remaining : headroom;
            uint256 supplied = _supplyToVenue(venue, amt);
            idleLedger -= supplied;
            deployed += supplied;
            remaining -= supplied;
        }
    }

    /// @dev Ensure idle holds at least `assets` by pulling the shortfall from
    ///      the withdrawQueue (best-effort, try/catch skip).
    function _pullForWithdraw(uint256 assets) internal {
        if (idleLedger >= assets) return;
        uint256 need = assets - idleLedger;
        uint256 len = withdrawQueue.length;
        for (uint256 i = 0; i < len && need > 0; i++) {
            uint256 got = _withdrawFromVenue(withdrawQueue[i], need);
            idleLedger += got;
            need = got >= need ? 0 : need - got;
        }
    }

    /// @dev Position value in `venue`, deposit-asset units. Conservative 0 on
    ///      a reverting wrapper view.
    function _venueAssets(address venue) internal view returns (uint256) {
        try IERC4626(venue).balanceOf(address(this)) returns (uint256 bal) {
            if (bal == 0) return 0;
            try IERC4626(venue).convertToAssets(bal) returns (uint256 v) {
                return v;
            } catch {
                return 0;
            }
        } catch {
            return 0;
        }
    }

    function _venueMaxWithdraw(address venue) internal view returns (uint256) {
        try IERC4626(venue).maxWithdraw(address(this)) returns (uint256 v) {
            return v;
        } catch {
            return 0;
        }
    }

    /// @dev Deposit `amount` deposit-asset into `venue`; measured by our own
    ///      asset-balance delta (a partial/refused accept must not desync the
    ///      ledger). Returns the amount actually deployed.
    function _supplyToVenue(address venue, uint256 amount) internal returns (uint256 supplied) {
        if (amount == 0) return 0;
        IERC20 a = IERC20(asset());
        uint256 pre = a.balanceOf(address(this));
        a.forceApprove(venue, amount);
        try IERC4626(venue).deposit(amount, address(this)) {} catch {}
        a.forceApprove(venue, 0);
        uint256 post = a.balanceOf(address(this));
        supplied = pre - post; // tokens that actually left the vault
    }

    /// @dev Withdraw up to `amount` deposit-asset from `venue` into the vault;
    ///      measured by asset-balance delta. Best-effort (try/catch skip).
    function _withdrawFromVenue(address venue, uint256 amount) internal returns (uint256 got) {
        if (amount == 0) return 0;
        uint256 max = _venueMaxWithdraw(venue);
        uint256 amt = amount < max ? amount : max;
        if (amt == 0) return 0;
        IERC20 a = IERC20(asset());
        uint256 pre = a.balanceOf(address(this));
        try IERC4626(venue).withdraw(amt, address(this), address(this)) {} catch {
            return 0;
        }
        got = a.balanceOf(address(this)) - pre;
    }

    /// @dev idle + Σ venue instant maxWithdraw (+ CDT buffer on a CDT vault).
    function _instantLiquidity() internal view returns (uint256) {
        uint256 liq = idleLedger;
        if (_isCdtVault()) liq += cdtBufferLedger;
        uint256 len = withdrawQueue.length;
        for (uint256 i = 0; i < len; i++) {
            liq += _venueMaxWithdraw(withdrawQueue[i]);
        }
        return liq;
    }
}
