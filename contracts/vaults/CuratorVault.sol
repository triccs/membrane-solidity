// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ERC4626} from "@openzeppelin/contracts/token/ERC20/extensions/ERC4626.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC4626} from "@openzeppelin/contracts/interfaces/IERC4626.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuardTransient} from
    "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {ICuratorVault} from "../interfaces/ICuratorVault.sol";
import {ICuratorRegistry} from "../interfaces/ICuratorRegistry.sol";
import {IPointsAwardable, PointsSystem} from "../PointsSystem.sol";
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

/// @title  CuratorVault
/// @notice ERC-4626 curator vault over protocol venue wrappers (existing
///         DeploymentVault instances), keyed by venue ADDRESS. Reimplements
///         the adopted MetaMorpho shapes (docs/CURATOR-LAYER-MAPPING.md) from
///         their SHAPE descriptions only — no GPL code copied. PORT-ONLY.
///
///         Implements ICuratorVault. Design anchors (honey-pot memo IDs):
///         - HP-11: CDT buffer (instance target fraction), serves CDT-side
///           obligations; redemption output tops it up.
///         - HP-30/34: standardized on-chain profit tracker — realized-gain
///           snapshot (zeroFloorSub), no charge on loss.
///         - HP-38c: settleProtocolPayment is PERMISSIONLESS.
///         - HP-3:  serveRedemption = in-place swap, position not closed.
///
///         Non-transferable shares (house rule, DeploymentVaultBase
///         precedent). Virtual-shares inflation defense via a decimals offset
///         (no dead-deposit bootstrap step). Split-direction rounding: the
///         inherited OZ ERC-4626 conversions round against the caller on every
///         money path (deposit → shares floor, withdraw → shares ceil, etc.).
contract CuratorVault is ERC4626, ReentrancyGuardTransient, ICuratorVault {
    using SafeERC20 for IERC20;
    using Math for uint256;

    // =================================================================
    // Constants (port-immutable)
    // =================================================================

    /// @dev Virtual-shares offset (10^OFFSET virtual shares/assets). Factory-
    ///      friendly inflation defense — no per-instance dead-deposit seed.
    uint8 internal constant DECIMALS_OFFSET = 6;

    /// @dev v1 iterable-set bound for BOTH queues (MetaMorpho uses 30; we
    ///      start conservative and re-measure per HP-54).
    uint256 internal constant MAX_QUEUE_LENGTH = 10;

    /// @dev Timelock duration bounds (the instance `timelock` is a
    ///      constructor param clamped to this window).
    uint256 internal constant MIN_TIMELOCK = 1 days;
    uint256 internal constant MAX_TIMELOCK = 2 weeks;

    uint256 internal constant WAD = 1e18;

    /// @dev TODO(S3): compat placeholder passed as `skinRatioWad` to
    ///      `PointsSystem.awardCuratorFee` until the family templates add
    ///      the time-weighted curatorSkin accumulator. MUST mirror
    ///      `PointsSystem.OWNER_TBD_SKIN_FLOOR_WAD` (mirror locked by
    ///      `test_AwardCuratorFee_*` value assertions in PointsSystem.t.sol
    ///      and the vault-side settle test).
    uint256 internal constant TODO_S3_SKIN_FLOOR_WAD = 1e16;

    // =================================================================
    // Immutable wiring
    // =================================================================

    /// @notice Protocol CDT token (buffer denomination). Equals `asset()` for
    ///         a CDT-deposit instance.
    IERC20 public immutable cdt;

    /// @notice Economic registry (bond/cap/rank/slash). Immutable.
    ICuratorRegistry public immutable registry;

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
    // Role square (owner / curator / allocator / guardian)
    // =================================================================

    address public owner;
    address public curator;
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

    struct PendingUint192 {
        uint192 value;
        uint64 validAt; // 0 ⇒ no pending change
    }

    /// @notice Pending (timelocked) cap RAISE per venue.
    mapping(address => PendingUint192) public pendingCap;
    /// @dev Membership flag so a venue is added to `withdrawQueue` exactly
    ///      once, on its first nonzero cap.
    mapping(address => bool) internal _inWithdrawQueue;

    // =================================================================
    // Ledgers + profit tracker
    // =================================================================

    /// @notice Idle deposit-asset held by the vault (NEVER `balanceOf` —
    ///         donations stay inert to the exchange rate).
    uint256 public idleLedger;
    /// @notice CDT buffer (HP-11), CDT units. Valued 1:1 in `totalAssets`
    ///         (peg-book convention, matches DeploymentVaultBase).
    uint256 public cdtBufferLedger;

    /// @notice Buffer target as a fraction of totalAssets (WAD). Instance
    ///         parameter (HP-11), priced by deposit competition.
    uint256 public override bufferTargetWad;

    /// @notice HP-30/34 snapshot: totalAssets at the last settlement (or the
    ///         principal-adjusted baseline). Gains are measured against it.
    uint256 public lastSettledAssets;

    /// @notice HP-2 three-way split, curator leg: the curator's declared
    ///         share of realized gain (WAD), paid at settlement in the
    ///         vault's deposit asset. Market-discovered per HP-36/§A4
    ///         ("how curators split user/owner shares" is deliberately not
    ///         limitable): the curator prices the fee, depositors price the
    ///         curator by arriving or leaving. NEVER counted toward
    ///         `recordPayment` — only the PROTOCOL cut may feed the
    ///         redemption ranking and the avoidance rate (HP-35b),
    ///         otherwise a curator could rank on money paid to itself.
    uint256 public curatorFeeWad;

    /// @notice Pending curator-fee INCREASE (HP-5 Flex precedent: rate
    ///         declarations are gated so depositors can exit first).
    ///         Decreases apply immediately.
    PendingUint192 public pendingCuratorFee;

    /// @notice Gate on curator-fee increases. Mirrors the registry's
    ///         `DECLARE_GATE_S` on the protocol-rate declaration.
    uint256 public constant CURATOR_FEE_GATE_S = 7 days;

    /// @notice Curator's affiliate (owner ruling 2026-08-20: affiliates are
    ///         paid + pointed for risk management). Takes
    ///         `curatorAffiliateShareWad` OF THE CURATOR'S OWN fee leg at
    ///         settlement — never out of the protocol or user cuts, so no
    ///         depositor-protection gate is needed: the setter only
    ///         redistributes money that was already the curator's.
    address public curatorAffiliate;

    /// @notice Share of the curator fee routed to the affiliate (WAD).
    uint256 public curatorAffiliateShareWad;

    // =================================================================
    // Events
    // =================================================================

    event OwnerSet(address indexed owner);
    event CuratorSet(address indexed curator);
    event GuardianSet(address indexed guardian);
    event AllocatorSet(address indexed allocator, bool enabled);
    event SupplyQueueSet(address indexed caller, address[] queue);
    event WithdrawQueueSet(address indexed caller, address[] queue);
    event CapSet(address indexed venue, uint256 cap);
    event PendingCapSubmitted(address indexed venue, uint256 cap, uint64 validAt);
    event PendingCapRevoked(address indexed venue);
    event Reallocated(address indexed caller, uint256 totalWithdrawn, uint256 totalSupplied);
    event ProtocolPaymentSettled(uint256 gain, uint256 paid);
    event CuratorFeeDeclared(uint256 feeWad, uint64 validAt);
    event CuratorFeeSet(uint256 feeWad);
    event CuratorFeeSettled(address indexed curator, uint256 amount);
    event CuratorAffiliateSet(address indexed affiliate, uint256 shareWad);
    event CuratorAffiliateFeeSettled(address indexed affiliate, uint256 amount);
    event RedemptionServed(address indexed lender, uint256 usdcServed, uint256 cdtIn);
    event BufferRebalanced(uint256 movedCdt, uint256 deployed);
    event BufferTargetSet(uint256 targetWad);

    // =================================================================
    // Errors
    // =================================================================

    error NotOwner();
    error NotCurator();
    error NotAllocator();
    error NotGuardianOrCurator();
    error NotRedemptionEngine();
    error HeldLedgerMismatch(uint256 held, uint256 tracked);
    error SharesNotTransferable();
    error ReceiverMustBeSender();
    error ZeroAddress();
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
    error CuratorFeeTooHigh();

    // =================================================================
    // Modifiers
    // =================================================================

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    modifier onlyCurator() {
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

    constructor(CoreParams memory p) ERC20(p.name, p.symbol) ERC4626(IERC20(p.asset)) {
        if (
            p.owner == address(0) || p.asset == address(0) || p.cdt == address(0)
                || p.registry == address(0) || p.revenueDistributor == address(0)
        ) revert ZeroAddress();
        // USDC instances need the draw-tracker seam for buffer re-conversion.
        if (p.asset != p.cdt && p.drawTracker == address(0)) revert ZeroAddress();
        if (p.timelock < MIN_TIMELOCK || p.timelock > MAX_TIMELOCK) revert TimelockOutOfBounds();
        if (p.bufferTargetWad > WAD) revert BufferTargetTooHigh();

        owner = p.owner;
        cdt = IERC20(p.cdt);
        registry = ICuratorRegistry(p.registry);
        drawTracker = ITransmuterDrawTracker(p.drawTracker);
        revenueDistributor = p.revenueDistributor;
        timelock = p.timelock;
        bufferTargetWad = p.bufferTargetWad;

        emit OwnerSet(p.owner);
        emit BufferTargetSet(p.bufferTargetWad);
    }

    // =================================================================
    // ERC-4626 identity: virtual-shares defense, non-transferable shares
    // =================================================================

    function _decimalsOffset() internal pure override returns (uint8) {
        return DECIMALS_OFFSET;
    }

    /// @dev Mint/burn only — shares are non-transferable (house rule).
    function _update(address from, address to, uint256 value) internal override {
        if (from != address(0) && to != address(0)) revert SharesNotTransferable();
        super._update(from, to, value);
    }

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
        lastSettledAssets += assets;
        _supplyToQueue(assets);
        _checkHeldLedgers();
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
        lastSettledAssets = _zeroFloorSub(lastSettledAssets, assets);
        _checkHeldLedgers();
    }

    /// @dev Exploit tripwire (state-vs-balance, owner requirement): the vault's
    ///      real held balances must always cover its instant-liquidity ledgers.
    ///      A drain that bypasses a ledger trips this immediately. `>=` tolerates
    ///      donations and venue-deployed capital (not held here). Called as the
    ///      last line of every path that moves idle asset or the CDT buffer.
    function _checkHeldLedgers() internal view {
        uint256 cdtHeld = cdt.balanceOf(address(this));
        if (cdtHeld < cdtBufferLedger) revert HeldLedgerMismatch(cdtHeld, cdtBufferLedger);
        uint256 assetHeld = IERC20(asset()).balanceOf(address(this));
        if (assetHeld < idleLedger) revert HeldLedgerMismatch(assetHeld, idleLedger);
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
        _checkHeldLedgers();
    }

    // =================================================================
    // Protocol payment (HP-30/34/38c)
    // =================================================================

    /// @notice PERMISSIONLESS. Realize gains since the last snapshot and pay
    ///         `declaredRate × realizedGain` to the RevenueDistributor, then
    ///         `registry.recordPayment`. No-op (returns 0) on zero/negative
    ///         gain (zeroFloorSub: no charge on loss; losses still liquidate).
    ///
    ///         PAYMENT MUST BE CDT (OWNER RULING 2026-07-21). The registry
    ///         ledger (`recordPayment` / `reportedAum`) is CDT-value WAD, so
    ///         the payment is denominated in CDT:
    ///         - CDT-denominated instance (`asset()==cdt`): the gathered payment
    ///           IS CDT — transfer + `recordPayment` directly, no conversion.
    ///         - Non-CDT instance: force-convert the gathered deposit-asset
    ///           payment → CDT via the Transmuter's PUBLIC `transmute` path
    ///           (the vault's `drawTracker` address). The HP-13 utilization fee
    ///           reduces the received CDT — INTENDED: a vault that pays in a
    ///           non-CDT asset takes a reduced realized margin (moving it up the
    ///           redemption queue). No try/catch: if the transmuter genuinely
    ///           cannot convert, this PERMISSIONLESS settle simply reverts and
    ///           is retried later; meanwhile the vault's realizedRate decays via
    ///           the trailing-30d window (redeemed first — the intended teeth).
    ///         Returns the CDT actually recorded.
    function settleProtocolPayment() external nonReentrant returns (uint256 paidCdt) {
        _applyPendingCuratorFee();
        uint256 ta = totalAssets();
        uint256 gain = _zeroFloorSub(ta, lastSettledAssets);
        if (gain == 0) return 0;

        uint256 rate = ICuratorRegistryDeclaredRate(address(registry)).declaredRate(address(this));
        uint256 protocolPay = gain.mulDiv(rate, WAD);
        // HP-2 three-way split: the curator's declared cut of the SAME
        // realized gain, capped so protocol + curator never exceed it. The
        // residual stays in the vault backing share price — the user cut.
        // An unset curator (address 0) earns nothing rather than bricking
        // this permissionless settle with a transfer-to-zero revert.
        uint256 curatorPay = curator == address(0) ? 0 : gain.mulDiv(curatorFeeWad, WAD);
        if (curatorPay > gain - protocolPay) curatorPay = gain - protocolPay;
        if (protocolPay == 0 && curatorPay == 0) {
            // Nothing owed: the gain is now recognized.
            lastSettledAssets = ta;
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
                // The gathered asset IS CDT — the registry pulls it and
                // records exactly what moved (atomic pay+record; the old
                // self-reported recordPayment is deleted per owner ruling).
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

        if (curatorActual > 0) {
            // Curator comp is paid in the DEPOSIT asset, un-converted and
            // un-ranked: only the protocol leg above touches the transmuter
            // (HP-13 fee is the protocol leg's cost) and only the protocol
            // leg reaches the ranking ledger (HP-35b — ranking on money
            // paid to yourself is the exact hole this ordering closes).
            // Affiliate leg (owner ruling 2026-08-20: affiliates are paid +
            // pointed for risk management): a curator-declared share OF THE
            // CURATOR'S OWN fee. The protocol and user cuts are untouched.
            uint256 affCut = 0;
            address aff = curatorAffiliate;
            if (aff != address(0) && curatorAffiliateShareWad > 0) {
                affCut = curatorActual.mulDiv(curatorAffiliateShareWad, WAD);
            }
            uint256 curatorNet = curatorActual - affCut;

            // Fee-sacrifice (owner design 2026-08-20): each earner is paid
            // (1 - r) of their leg; the sacrificed share is simply NOT
            // debited from `idleLedger`, so it stays in totalAssets and
            // backs the share price — the vault's depositors ARE the
            // "others" being boosted. The end-of-settle
            // `lastSettledAssets = totalAssets()` snapshot absorbs the
            // retained amount, so it is never re-charged as next-period
            // gain. Points stay on the FULL leg values; the multiplier is
            // applied inside the PointsSystem off the same election state.
            address ps = registry.pointsSystem();
            uint256 affPayout = affCut;
            uint256 curatorPayout = curatorNet;
            if (ps != address(0)) {
                if (affCut > 0) {
                    affPayout = affCut
                        - affCut.mulDiv(
                            IPointsAwardable(ps).sacrificeRatioWad(
                                aff, PointsSystem.Class.RiskManager
                            ),
                            WAD
                        );
                }
                if (curatorNet > 0) {
                    curatorPayout = curatorNet
                        - curatorNet.mulDiv(
                            IPointsAwardable(ps).sacrificeRatioWad(
                                curator, PointsSystem.Class.RiskManager
                            ),
                            WAD
                        );
                }
            }

            idleLedger -= affPayout + curatorPayout;
            if (affPayout > 0) {
                IERC20(asset()).safeTransfer(aff, affPayout);
            }
            if (affCut > 0) emit CuratorAffiliateFeeSettled(aff, affPayout);
            if (curatorPayout > 0) {
                IERC20(asset()).safeTransfer(curator, curatorPayout);
            }
            emit CuratorFeeSettled(curator, curatorPayout);

            // RiskManager-class emission weight = dollar value EARNED by
            // each actor (gross of sacrifice), 1e18-normalized (owner
            // rulings: curator is risk-management class; affiliates are
            // pointed in the class their affiliate earns in). Best-effort:
            // points being unwired or reverting must never brick this
            // permissionless settle.
            if (ps != address(0)) {
                uint256 scale = 10 ** (18 - ERC20(asset()).decimals());
                if (curatorNet > 0) {
                    // TODO(S3): this vault has no skin measurement yet —
                    // the family templates (S3+) add the time-weighted
                    // curatorSkin accumulator and the realized gain ratio.
                    // Until then: pass the skin FLOOR (every curator gets
                    // the same floor multiplier, so pro-rata shares among
                    // curators are unchanged — neutral-ish) and 0 gain
                    // ratio (no L3 earn-back through this path). L2
                    // vesting applies regardless.
                    try IPointsAwardable(ps).awardCuratorFee(
                        curator,
                        curatorNet * scale,
                        TODO_S3_SKIN_FLOOR_WAD,
                        0
                    ) {} catch {}
                }
                if (affCut > 0) {
                    try IPointsAwardable(ps).awardAffiliateFee(
                        aff, affCut * scale, PointsSystem.Class.RiskManager
                    ) {} catch {}
                }
            }
        }

        lastSettledAssets = totalAssets();
        emit ProtocolPaymentSettled(gain, paidCdt);
        _checkHeldLedgers();
    }

    /// @notice Curator-facing wrapper for the registry's protocol-rate
    ///         declaration. Without this a plain CuratorVault could never
    ///         call `declareRate` (registry auth is `msg.sender == vault`),
    ///         so `declaredRate` sat at 0 forever: the vault paid nothing,
    ///         lived in the bottom redemption bucket, and polluted the
    ///         avoidance rate. The registry's own 7-day gate still applies.
    function declareProtocolRate(uint256 rateWad) external onlyCurator {
        registry.declareRate(address(this), rateWad);
    }

    /// @notice Declare the curator fee (WAD share of realized gain).
    ///         Decreases apply immediately; increases mature after
    ///         `CURATOR_FEE_GATE_S` so depositors can exit first (HP-5
    ///         precedent). Anyone can finalize a matured increase via
    ///         `applyCuratorFee`, and settlement applies it automatically.
    function declareCuratorFee(uint256 feeWad) external onlyCurator {
        if (feeWad > WAD) revert CuratorFeeTooHigh();
        if (feeWad <= curatorFeeWad) {
            curatorFeeWad = feeWad;
            delete pendingCuratorFee;
            emit CuratorFeeSet(feeWad);
        } else {
            uint64 validAt = uint64(block.timestamp + CURATOR_FEE_GATE_S);
            pendingCuratorFee = PendingUint192({value: uint192(feeWad), validAt: validAt});
            emit CuratorFeeDeclared(feeWad, validAt);
        }
    }

    /// @notice Finalize a matured curator-fee increase. Permissionless.
    function applyCuratorFee() external {
        _applyPendingCuratorFee();
    }

    /// @notice Declare the curator's affiliate and their share (WAD) of the
    ///         curator fee. Immediate — no gate, because this redistributes
    ///         only the curator's own leg; depositors and the protocol are
    ///         unaffected (§A4: how curators split their take is
    ///         deliberately not limitable). Zero address or zero share
    ///         disables the affiliate leg.
    function setCuratorAffiliate(address affiliate, uint256 shareWad) external onlyCurator {
        if (shareWad > WAD) revert CuratorFeeTooHigh();
        curatorAffiliate = affiliate;
        curatorAffiliateShareWad = shareWad;
        emit CuratorAffiliateSet(affiliate, shareWad);
    }

    /// @dev No-op unless a pending increase has matured.
    function _applyPendingCuratorFee() internal {
        PendingUint192 memory p = pendingCuratorFee;
        if (p.validAt != 0 && block.timestamp >= p.validAt) {
            curatorFeeWad = uint256(p.value);
            delete pendingCuratorFee;
            emit CuratorFeeSet(uint256(p.value));
        }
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
    ///         lane always settles in USDC (G9): a USDC-denominated vault serves
    ///         from venue instant liquidity; a non-USDC vault must have
    ///         sourced/swapped USDC (a required ruleset) and serves from its
    ///         held USDC balance — otherwise it under-serves and the engine
    ///         slashes it. Only the CDT matching the USDC actually served is
    ///         pulled (G2: no leak on under-serve). Auth: registry-sourced engine.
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
                lastSettledAssets += (cdtKeep - usdcServed);
            } else {
                lastSettledAssets = _zeroFloorSub(lastSettledAssets, usdcServed - cdtKeep);
            }
        }

        emit RedemptionServed(lender, usdcServed, cdtKeep);
        _checkHeldLedgers();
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

    /// @notice PERMISSIONLESS crank. When the CDT buffer is ABOVE target,
    ///         push the excess DOWN into venues:
    ///         - CDT instance: deposit the excess CDT straight into venues via
    ///           the supply walk (no conversion needed).
    ///         - USDC instance: convert excess CDT → deposit-asset via the
    ///           draw tracker (CDT→USDC is the DRAW direction, HP-23 budget),
    ///           then deploy. W4-INTEGRATION-PENDING: the draw/retire budget
    ///           and the HP-13 utilization fee live inside the Transmuter
    ///           (M3/W4); this vault only holds the `drawForVault` seam call.
    ///
    ///         NOTE (seam ambiguity, flagged in the module report): the memo
    ///         text references `retireForVault` for buffer re-conversion, but
    ///         retire is USDC→CDT; converting buffer CDT into venue USDC is the
    ///         CDT→USDC DRAW direction, hence `drawForVault` here. Below-target
    ///         top-UP (drawing CDT from elsewhere) is intentionally NOT done in
    ///         v1.
    function rebalanceBuffer() external override nonReentrant {
        uint256 targetAbs = totalAssets().mulDiv(bufferTargetWad, WAD);
        if (cdtBufferLedger <= targetAbs) return;
        uint256 excess = cdtBufferLedger - targetAbs;

        if (_isCdtVault()) {
            cdtBufferLedger -= excess;
            idleLedger += excess;
            uint256 deployed = _supplyToQueue(excess);
            emit BufferRebalanced(excess, deployed);
            _checkHeldLedgers();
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
            lastSettledAssets += (usdcOut - excess);
        } else {
            lastSettledAssets = _zeroFloorSub(lastSettledAssets, excess - usdcOut);
        }
        idleLedger += usdcOut;
        uint256 dep = _supplyToQueue(usdcOut);
        emit BufferRebalanced(excess, dep);
        _checkHeldLedgers();
    }

    // =================================================================
    // Venue cap management (curator; timelocked RAISE, immediate lower)
    // =================================================================

    /// @notice Curator: set a venue cap. Lowering (or first setting from 0 to
    ///         a lower-or-equal value) is IMMEDIATE; RAISING is timelocked via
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

    /// @notice Guardian (or curator): revoke a pending cap raise. Revoke-only
    ///         — the guardian can never move funds or raise a cap.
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
    // Role administration
    // =================================================================

    function setCurator(address newCurator) external onlyOwner {
        curator = newCurator;
        emit CuratorSet(newCurator);
    }

    function setGuardian(address newGuardian) external onlyOwner {
        guardian = newGuardian;
        emit GuardianSet(newGuardian);
    }

    function setIsAllocator(address allocator, bool enabled) external onlyOwner {
        isAllocator[allocator] = enabled;
        emit AllocatorSet(allocator, enabled);
    }

    function transferOwnership(address newOwner) external onlyOwner {
        if (newOwner == address(0)) revert ZeroAddress();
        owner = newOwner;
        emit OwnerSet(newOwner);
    }

    function setBufferTargetWad(uint256 newTargetWad) external onlyCurator {
        if (newTargetWad > WAD) revert BufferTargetTooHigh();
        bufferTargetWad = newTargetWad;
        emit BufferTargetSet(newTargetWad);
    }


    // =================================================================
    // Internal helpers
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

    function _zeroFloorSub(uint256 a, uint256 b) internal pure returns (uint256) {
        return a > b ? a - b : 0;
    }
}
