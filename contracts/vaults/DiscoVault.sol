// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ERC4626} from "@openzeppelin/contracts/token/ERC20/extensions/ERC4626.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {AlignedVaultBase} from "./AlignedVaultBase.sol";
import {IPointsAwardable, PointsSystem} from "../PointsSystem.sol";

/// @dev Minimal seam to the LtvDisco surface a pooled depositor uses. The
///      vault is a plain depositor: `submitDeposit` (MBRN in), the two-step
///      unstake (`requestUnstake`/`completeUnstake`/`restake`), the CDT
///      revenue claim, and the loss-adjusted book views. Selector-gated
///      against the real `LtvDisco` ABI (scripts/selector-conformance.json).
interface ILtvDiscoBacking {
    function submitDeposit(
        bytes32 asset,
        uint256 slot,
        uint256 amount,
        address user,
        address revenueDestination
    ) external returns (bytes32 key);

    function requestUnstake(bytes32 depositKey, uint256 vtAmount)
        external
        returns (bytes32 requestKey);

    function completeUnstake(bytes32 requestKey) external;

    function restake(bytes32 requestKey) external;

    function claimRevenueForUser(address user, bytes32 asset) external returns (uint256 paid);

    function moveDeposit(bytes32 depositKey, uint256 newSlot, bool isLowerLTV) external;

    function requestLowerLTVMove(
        bytes32 depositKey,
        bytes32 asset,
        uint256 srcSlot,
        uint256 dstSlot,
        uint256 vtAmount
    ) external returns (uint256 intentId);

    function cancelLowerLTVMove(uint256 intentId) external;

    function userBalanceOf(address user, bytes32 asset) external view returns (uint256);

    /// @dev Q83: MBRN a completed unstake request paid out (exact; 0 if the
    ///      deposit's LTV slot had been wiped by a slash). Replaces the
    ///      `VT × (1 − depositLossIndex)` estimate — the per-asset loss index
    ///      no longer exists (each LTV slot is its own share pool).
    function completedUnstakePayout(bytes32 requestKey) external view returns (uint256);

    function unstakeRequests(bytes32 key)
        external
        view
        returns (
            bytes32 depositKey,
            address user,
            uint256 vaultTokens,
            uint256 createdAt,
            uint256 unlockTime,
            uint256 expireTime,
            bool active
        );

    function backingDeposits(bytes32 key)
        external
        view
        returns (
            address user,
            address depositor,
            address revenueDestination,
            uint256 vaultTokens,
            uint256 lastClaimedAt,
            uint256 startTime,
            bool exists
        );
}

/// @dev Minimal seam to the PointsSystem epoch-claim path. The vault claims
///      its OWN Lender-class MBRN (accrued to the vault address by LtvDisco's
///      `awardLenderRevenue` on every revenue claim) — no delegation surface.
interface IPointsEpochClaim {
    function claim(uint256 epoch, PointsSystem.Class class_) external returns (uint256 amount);
}

/// @title  DiscoVault
/// @notice The pooled-disco family template (S5 of the wrapped-family
///         consolidation, doc §6 RULED 2026-08-23): users deposit MBRN into
///         an ERC-4626 vault; the CURATOR manages a pooled LtvDisco
///         backing-deposit book on their behalf (which collateral denoms to
///         back, LTV-band slot placement), replacing the per-user manager
///         machinery deleted in Stage 1. PORT-ONLY — no Rust analogue.
///
///         `is AlignedVaultBase`: the L1 honest time-weighted skin, the L3
///         realized-loss bridge (points forfeiture + pro-rata bond slash),
///         the curator-fee declare flow + affiliate leg, and the fee
///         epoch/vesting clock are all inherited.
///
///         ── TWO-TOKEN ECONOMICS (the disco reality) ──
///         LtvDisco backing principal is MBRN (the vault asset); revenue is
///         CDT. MBRN principal NEVER gains — it only bleeds via
///         slot haircuts when liquidation backing is consumed (the LTV slot
///         a backing deposit sits in is slashed highest-slot-first).
///         So the base's gain-side settle (`_settleCuratorLeg`, MBRN-
///         denominated) is intentionally UNUSED; the base carries the loss
///         side (L1/L3/bridge) over MBRN, and this template adds a parallel
///         CDT revenue leg (doc §3 P2: "managerFee bps on claimed revenue"):
///         - curator fee = `curatorFeeWad` × claimed CDT revenue, buffered in
///           CDT FIFO epoch buckets with the SAME vesting clock (G);
///         - the CDT buffer VESTS ONLY — it does NOT first-loss absorb,
///           because vault losses are MBRN-denominated and no CDT→MBRN venue
///           exists (the base's MBRN buffer seam stays wired but is always
///           empty, so `_absorbLossFromBuffer` draws 0 by construction);
///         - the depositor remainder streams out as CDT dividends via a
///           MasterChef accumulator (`accCdtPerShare`).
///
///         ── LENDER-POINTS PASS-THROUGH (template obligation, doc §6) ──
///         LtvDisco awards Lender-class weight to the DEPOSITOR address —
///         this vault. `claimLenderPoints` claims the vault's own MBRN from
///         PointsSystem per closed epoch and folds it into a second
///         MasterChef accumulator (`accMbrnPerShare`); users `collect()`
///         their pro-rata share. Accruals settle on every share mint/burn
///         (BEFORE the balance change), so a late depositor cannot capture
///         already-claimed emissions — the guarantee a rogue wrapper can
///         only make trust-me.
///
///         ── VALUATION CONVENTIONS (flagged) ──
///         `awardCuratorFee` dollarValue = CDT fee (CDT ≈ $1, the ambient
///         PointsSystem convention). `gainRatioWad` = claimed CDT ÷ managed
///         MBRN TVL and the base skin ratio mixes the CDT-WAD bond with MBRN
///         share value — both treat 1 MBRN ≈ 1 CDT for RATIO-shaping
///         purposes only; no funds move on these numbers.
contract DiscoVault is AlignedVaultBase {
    using SafeERC20 for IERC20;
    using Math for uint256;

    // =================================================================
    // Constants
    // =================================================================

    /// @dev Bound on the backed-denom set — `totalAssets` loops it.
    uint256 internal constant MAX_BACKED_DENOMS = 10;

    /// @dev Bound on concurrently pending unstake requests — `totalAssets`
    ///      loops them too.
    uint256 internal constant MAX_PENDING_UNSTAKES = 10;

    /// @dev MasterChef accumulator precision (shares carry a 1e6 virtual
    ///      offset, so 1e18 would round pro-rata slices to zero).
    uint256 internal constant ACC_PRECISION = 1e36;

    // =================================================================
    // Immutable wiring
    // =================================================================

    /// @notice The LtvDisco this vault's pooled backing book lives in.
    ILtvDiscoBacking public immutable disco;

    /// @notice CDT — LtvDisco's revenue settlement currency.
    IERC20 public immutable cdt;

    // =================================================================
    // MBRN backing ledgers
    // =================================================================

    /// @notice Idle MBRN held by the vault and owned by depositors (NEVER
    ///         `balanceOf` — donations and unsynced unstake proceeds stay
    ///         inert). The base's backing seam (`_creditBacking`/
    ///         `_debitBacking`) moves this ledger.
    uint256 public idleLedger;

    /// @notice Enumerable set of denoms with live (or in-flight) backing.
    bytes32[] public backedDenoms;
    mapping(bytes32 => bool) public isBackedDenom;

    /// @notice In-flight unstake bookkeeping. `completeUnstake` is
    ///         PERMISSIONLESS on LtvDisco, so a third party can complete the
    ///         vault's request and land MBRN here untracked; these records
    ///         let `totalAssets` keep valuing the proceeds (no phantom loss
    ///         → no griefable bond slash) until `syncBackingWithdraw` books
    ///         them into idle.
    struct PendingUnstake {
        bytes32 denom;
        bytes32 depositKey;
        uint256 vt; // VT amount requested (== VT burned at completion)
        uint256 vtAtRequest; // deposit's total VT at request time (discriminator)
        bool exists;
    }

    bytes32[] public pendingUnstakeKeys;
    mapping(bytes32 => PendingUnstake) public pendingUnstakeOf;
    /// @dev One pending request per deposit key, so the completion burn is
    ///      exactly `vt` and the pruned-vs-completed discriminator is sound.
    mapping(bytes32 => bool) public depositKeyHasPending;

    // =================================================================
    // CDT revenue leg — curator fee buffer (G, vest-only) + dividends
    // =================================================================

    /// @notice Buffered curator CDT fees (Gearbox G shape, CDT-denominated
    ///         twin of the base's buffer). VEST-ONLY: MBRN losses cannot be
    ///         absorbed by CDT without a conversion venue, so this buffer
    ///         never first-loss draws — it only defers the curator's fee
    ///         `VESTING_EPOCHS` behind the loss window.
    uint256 public cdtFeeBufferLedger;
    mapping(uint256 epoch => uint256 amount) public cdtFeeBufferByEpoch;
    uint256 internal cdtFeeBufferHeadEpoch;

    /// @notice Depositor CDT dividend accumulator (1e36 per-share).
    uint256 public accCdtPerShare;
    /// @notice CDT held for depositors but not yet collected.
    uint256 public undistributedCdt;

    // =================================================================
    // Lender-points pass-through (template obligation, doc §6)
    // =================================================================

    /// @notice Lender-class MBRN emission accumulator (1e36 per-share).
    uint256 public accMbrnPerShare;
    /// @notice Claimed-but-uncollected pass-through MBRN. EXCLUDED from
    ///         `totalAssets` and from `idleLedger` — same-token discipline:
    ///         emissions belong to shareholders individually, never to the
    ///         share price.
    uint256 public undistributedLenderMbrn;

    struct UserAccrual {
        uint256 mbrnAccCheckpoint;
        uint256 cdtAccCheckpoint;
        uint256 pendingMbrn;
        uint256 pendingCdt;
    }

    mapping(address => UserAccrual) public accrualOf;

    // =================================================================
    // Events
    // =================================================================

    event BackingOpened(bytes32 indexed denom, bytes32 indexed depositKey, uint256 slot, uint256 amount);
    event BackingWithdrawRequested(
        bytes32 indexed denom, bytes32 indexed depositKey, bytes32 indexed requestKey, uint256 vt
    );
    event BackingWithdrawSynced(bytes32 indexed requestKey, uint256 credited, bool pruned);
    event BackingWithdrawCancelled(bytes32 indexed requestKey);
    event DenomPruned(bytes32 indexed denom);
    event RevenueProcessed(uint256 arrived, uint256 curatorBuffered, uint256 affiliatePaid, uint256 toDepositors);
    event BufferedCdtFeesWithdrawn(address indexed curator, uint256 amount, uint256 throughEpoch);
    event LenderPointsClaimed(uint256 indexed epoch, uint256 amount);
    event Collected(address indexed user, uint256 mbrnOut, uint256 cdtOut);

    // =================================================================
    // Errors — family-shared errors DECLARED here (base seam pattern:
    // `DiscoVault.<Error>.selector` resolves) + disco-specific ones.
    // =================================================================

    error NotOwner();
    error NotCurator();
    error SharesNotTransferable();
    error CuratorFeeTooHigh();
    error ReceiverMustBeSender();
    error HeldLedgerMismatch(uint256 held, uint256 tracked);
    error InsufficientIdle(uint256 want, uint256 have);
    error TooManyDenoms();
    error TooManyPendingUnstakes();
    error PendingUnstakeExists(bytes32 depositKey);
    error UnknownPendingUnstake(bytes32 requestKey);
    error UnstakeStillActive(bytes32 requestKey);
    error DenomNotEmpty(bytes32 denom);
    error UnknownDenom(bytes32 denom);
    error NoShares();

    // =================================================================
    // Modifiers (base seams)
    // =================================================================

    modifier onlyOwner() override {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    modifier onlyCurator() override {
        if (msg.sender != curator && msg.sender != owner) revert NotCurator();
        _;
    }

    // =================================================================
    // Constructor
    // =================================================================

    struct CoreParams {
        address owner;
        address mbrn; // vault asset == LtvDisco deposit token
        string name;
        string symbol;
        address registry;
        address disco;
        address cdt;
    }

    constructor(CoreParams memory p)
        AlignedVaultBase(p.owner, IERC20(p.mbrn), p.name, p.symbol, p.registry)
    {
        if (p.disco == address(0) || p.cdt == address(0)) revert ZeroAddress();
        disco = ILtvDiscoBacking(p.disco);
        cdt = IERC20(p.cdt);
    }

    // =================================================================
    // Template seam implementations (base hooks)
    // =================================================================

    function _guardTransfer(address from, address to) internal pure override {
        if (from != address(0) && to != address(0)) revert SharesNotTransferable();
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

    /// @dev Exploit tripwire: real held balances must cover every tracked
    ///      ledger, on BOTH tokens. `>=` tolerates donations and unsynced
    ///      unstake proceeds (not yet booked anywhere).
    function _checkBacking() internal view override {
        IERC20 a = IERC20(asset());
        uint256 mbrnHeld = a.balanceOf(address(this));
        uint256 mbrnTracked = idleLedger + undistributedLenderMbrn + feeBufferLedger;
        if (mbrnHeld < mbrnTracked) revert HeldLedgerMismatch(mbrnHeld, mbrnTracked);
        uint256 cdtHeld = cdt.balanceOf(address(this));
        uint256 cdtTracked = cdtFeeBufferLedger + undistributedCdt;
        if (cdtHeld < cdtTracked) revert HeldLedgerMismatch(cdtHeld, cdtTracked);
    }

    // =================================================================
    // totalAssets = idle + Σ loss-adjusted disco book + in-flight unstakes
    // =================================================================

    /// @notice Managed MBRN: idle + the loss-adjusted live backing book
    ///         (`userBalanceOf` = Σ deposit VT at its LTV-slot rate) +
    ///         completed-but-unsynced unstake proceeds (the EXACT MBRN the
    ///         disco recorded as paid). The Lender-points pot and donations
    ///         are excluded by construction.
    function totalAssets() public view override returns (uint256) {
        uint256 sum = idleLedger;
        uint256 n = backedDenoms.length;
        for (uint256 i = 0; i < n; i++) {
            sum += disco.userBalanceOf(address(this), backedDenoms[i]);
        }
        uint256 m = pendingUnstakeKeys.length;
        for (uint256 i = 0; i < m; i++) {
            sum += _pendingUnstakeValue(pendingUnstakeKeys[i]);
        }
        return sum;
    }

    /// @dev Value of a pending unstake record NOT already carried by
    ///      `userBalanceOf`:
    ///      - request still active → VT not burned yet → 0 extra;
    ///      - request gone + deposit VT reduced → COMPLETED by someone; the
    ///        MBRN is physically here but unbooked → value it;
    ///      - request gone + deposit VT untouched → pruned-expired GC
    ///        (nothing moved; VT still live in the book) → 0 extra.
    function _pendingUnstakeValue(bytes32 requestKey) internal view returns (uint256) {
        PendingUnstake storage p = pendingUnstakeOf[requestKey];
        (,,,,,, bool active) = disco.unstakeRequests(requestKey);
        if (active) return 0;
        (,,, uint256 vtNow,,,) = disco.backingDeposits(p.depositKey);
        if (vtNow >= p.vtAtRequest) return 0; // pruned, not completed
        return disco.completedUnstakePayout(requestKey);
    }

    // =================================================================
    // Deposit / withdraw — idle-bounded (the 14d unstake cooldown means
    // only idle MBRN is instant liquidity)
    // =================================================================

    function _deposit(address caller, address receiver, uint256 assets, uint256 shares)
        internal
        override
        nonReentrant
    {
        if (receiver != caller) revert ReceiverMustBeSender();
        super._deposit(caller, receiver, assets, shares);
        idleLedger += assets;
        _baselineAdd(assets);
        _checkBacking();
    }

    function _withdraw(address caller, address receiver, address owner_, uint256 assets, uint256 shares)
        internal
        override
        nonReentrant
    {
        if (receiver != caller || owner_ != caller) revert ReceiverMustBeSender();
        if (assets > idleLedger) revert InsufficientIdle(assets, idleLedger);
        idleLedger -= assets;
        _baselineSub(assets);
        super._withdraw(caller, receiver, owner_, assets, shares);
        _checkBacking();
    }

    /// @notice Bounded to idle MBRN (DeploymentVaultBase H11 precedent): a
    ///         request never burns more shares than the vault can serve now.
    function maxWithdraw(address owner_) public view override returns (uint256) {
        uint256 claim = convertToAssets(balanceOf(owner_));
        uint256 liquid = idleLedger;
        return claim < liquid ? claim : liquid;
    }

    function maxRedeem(address owner_) public view override returns (uint256) {
        uint256 bal = balanceOf(owner_);
        uint256 maxA = maxWithdraw(owner_);
        if (convertToAssets(bal) <= maxA) return bal;
        return convertToShares(maxA);
    }

    // =================================================================
    // Curator backing ops (the disco book)
    // =================================================================

    /// @notice Open a backing deposit: move `amount` idle MBRN into LtvDisco
    ///         under `denom` at LTV-band `slot`. The vault is the deposit
    ///         owner and its own revenue destination. totalAssets-neutral
    ///         (1:1 entry mint per LtvDisco's LTV-C-02 entry rule).
    function openBacking(bytes32 denom, uint256 slot, uint256 amount)
        external
        onlyCurator
        nonReentrant
        returns (bytes32 depositKey)
    {
        if (amount > idleLedger) revert InsufficientIdle(amount, idleLedger);
        if (!isBackedDenom[denom]) {
            if (backedDenoms.length >= MAX_BACKED_DENOMS) revert TooManyDenoms();
            backedDenoms.push(denom);
            isBackedDenom[denom] = true;
        }
        idleLedger -= amount;
        IERC20 a = IERC20(asset());
        a.forceApprove(address(disco), amount);
        depositKey = disco.submitDeposit(denom, slot, amount, address(0), address(this));
        a.forceApprove(address(disco), 0);
        emit BackingOpened(denom, depositKey, slot, amount);
        _checkBacking();
    }

    /// @notice Start the two-step exit for `vt` vault-tokens of a backing
    ///         deposit. LtvDisco auto-claims pending CDT revenue here — it
    ///         lands in the vault and is picked up by `processRevenue`.
    function requestBackingWithdraw(bytes32 denom, bytes32 depositKey, uint256 vt)
        external
        onlyCurator
        nonReentrant
        returns (bytes32 requestKey)
    {
        if (!isBackedDenom[denom]) revert UnknownDenom(denom);
        if (depositKeyHasPending[depositKey]) revert PendingUnstakeExists(depositKey);
        if (pendingUnstakeKeys.length >= MAX_PENDING_UNSTAKES) revert TooManyPendingUnstakes();

        (,,, uint256 vtNow,,,) = disco.backingDeposits(depositKey);
        requestKey = disco.requestUnstake(depositKey, vt);

        pendingUnstakeOf[requestKey] =
            PendingUnstake({denom: denom, depositKey: depositKey, vt: vt, vtAtRequest: vtNow, exists: true});
        pendingUnstakeKeys.push(requestKey);
        depositKeyHasPending[depositKey] = true;
        emit BackingWithdrawRequested(denom, depositKey, requestKey, vt);
    }

    /// @notice Book an unstake's proceeds into idle. PERMISSIONLESS:
    ///         - request still active + window open → the vault completes it
    ///           itself and credits the measured MBRN delta;
    ///         - already completed by a third party → credit the estimated
    ///           proceeds (clamped to the real untracked surplus);
    ///         - pruned-expired → just drop the record (VT never left the
    ///           book; the curator can re-request).
    function syncBackingWithdraw(bytes32 requestKey) external nonReentrant returns (uint256 credited) {
        PendingUnstake memory p = pendingUnstakeOf[requestKey];
        if (!p.exists) revert UnknownPendingUnstake(requestKey);
        (,,,,,, bool active) = disco.unstakeRequests(requestKey);

        bool pruned = false;
        IERC20 a = IERC20(asset());
        if (active) {
            uint256 pre = a.balanceOf(address(this));
            disco.completeUnstake(requestKey); // reverts if window not open
            credited = a.balanceOf(address(this)) - pre;
        } else {
            (,,, uint256 vtNow,,,) = disco.backingDeposits(p.depositKey);
            if (vtNow < p.vtAtRequest) {
                // Completed by someone else: proceeds already sit here
                // untracked. Take the exact payout the disco recorded and
                // clamp to the real surplus so the tripwire can never trip.
                uint256 est = disco.completedUnstakePayout(requestKey);
                uint256 surplus =
                    a.balanceOf(address(this)) - (idleLedger + undistributedLenderMbrn + feeBufferLedger);
                credited = est < surplus ? est : surplus;
            } else {
                pruned = true; // expired + GC'd: nothing moved
            }
        }

        idleLedger += credited;
        _removePendingUnstake(requestKey, p.depositKey);
        emit BackingWithdrawSynced(requestKey, credited, pruned);
        _checkBacking();
    }

    /// @notice Cancel (re-stake) a still-active unstake request — also the
    ///         recovery path for a missed execution window.
    function cancelBackingWithdraw(bytes32 requestKey) external onlyCurator nonReentrant {
        PendingUnstake memory p = pendingUnstakeOf[requestKey];
        if (!p.exists) revert UnknownPendingUnstake(requestKey);
        disco.restake(requestKey); // reverts if the request is gone → use sync
        _removePendingUnstake(requestKey, p.depositKey);
        emit BackingWithdrawCancelled(requestKey);
    }

    /// @notice Drop a denom whose book is fully closed (no live balance, no
    ///         in-flight unstakes) from the totalAssets loop.
    function pruneDenom(bytes32 denom) external onlyCurator {
        if (!isBackedDenom[denom]) revert UnknownDenom(denom);
        if (disco.userBalanceOf(address(this), denom) != 0) revert DenomNotEmpty(denom);
        uint256 m = pendingUnstakeKeys.length;
        for (uint256 i = 0; i < m; i++) {
            if (pendingUnstakeOf[pendingUnstakeKeys[i]].denom == denom) revert DenomNotEmpty(denom);
        }
        uint256 n = backedDenoms.length;
        for (uint256 i = 0; i < n; i++) {
            if (backedDenoms[i] == denom) {
                backedDenoms[i] = backedDenoms[n - 1];
                backedDenoms.pop();
                break;
            }
        }
        isBackedDenom[denom] = false;
        emit DenomPruned(denom);
    }

    /// @notice LTV-band placement (the curator's placement parameter). Q83:
    ///         a slot move is REAL — the slot is the backing's LTV vote and
    ///         its place in the slash order (highest slot loses first) and in
    ///         the revenue split. Higher-LTV is immediate, lower-LTV rides the
    ///         disco's gated intent flow (`executeLowerLTVMove` is
    ///         permissionless there). A move takes the whole deposit and is
    ///         refused while the deposit has a pending unstake.
    function moveBackingSlot(bytes32 depositKey, uint256 newSlot) external onlyCurator {
        disco.moveDeposit(depositKey, newSlot, false);
    }

    function requestBackingSlotLower(
        bytes32 depositKey,
        bytes32 denom,
        uint256 srcSlot,
        uint256 dstSlot,
        uint256 vt
    ) external onlyCurator returns (uint256 intentId) {
        return disco.requestLowerLTVMove(depositKey, denom, srcSlot, dstSlot, vt);
    }

    function cancelBackingSlotLower(uint256 intentId) external onlyCurator {
        disco.cancelLowerLTVMove(intentId);
    }

    function _removePendingUnstake(bytes32 requestKey, bytes32 depositKey) internal {
        delete pendingUnstakeOf[requestKey];
        depositKeyHasPending[depositKey] = false;
        uint256 m = pendingUnstakeKeys.length;
        for (uint256 i = 0; i < m; i++) {
            if (pendingUnstakeKeys[i] == requestKey) {
                pendingUnstakeKeys[i] = pendingUnstakeKeys[m - 1];
                pendingUnstakeKeys.pop();
                break;
            }
        }
    }

    // =================================================================
    // Realized-loss settle (the base loss bridge over the MBRN book)
    // =================================================================

    /// @notice PERMISSIONLESS. Recognize a realized MBRN principal loss
    ///         (`depositLossIndex` haircut on the vault's disco book — the
    ///         P2 population's L3 signal, doc §3) and run the base bridge:
    ///         points forfeiture (`reportCuratorLoss`) + pro-rata bond slash
    ///         (`slashOnLoss`). The base MBRN fee buffer is empty by
    ///         construction, so first-loss absorption draws 0 (see the
    ///         contract NatSpec). Upward drift re-baselines.
    function settleLoss() external nonReentrant {
        uint256 ta = _managedTVL();
        if (ta < lastSettledAssets) {
            uint256 floor_ = lossFloorAssets;
            uint256 refAssets =
                floor_ != 0 && floor_ < lastSettledAssets ? floor_ : lastSettledAssets;
            if (ta < refAssets) _handleRealizedLoss(ta, refAssets);
            return;
        }
        if (ta > lastSettledAssets) {
            lastSettledAssets = ta;
            delete lossFloorAssets;
        }
    }

    // =================================================================
    // CDT revenue leg — claim, split, buffer, dividends, points
    // =================================================================

    /// @notice Pull the vault's pending CDT revenue for `denoms` from
    ///         LtvDisco, then process everything that arrived.
    function claimRevenue(bytes32[] calldata denoms) external nonReentrant returns (uint256 processed) {
        for (uint256 i = 0; i < denoms.length; i++) {
            disco.claimRevenueForUser(address(this), denoms[i]);
        }
        return _processRevenue();
    }

    /// @notice Process CDT already sitting here (third parties can trigger
    ///         LtvDisco's `claimRevenueForUser(vault, denom)` directly, and
    ///         `requestUnstake` auto-claims). PERMISSIONLESS.
    function processRevenue() external nonReentrant returns (uint256 processed) {
        return _processRevenue();
    }

    /// @dev Everything CDT held beyond the two tracked CDT pots is newly
    ///      arrived revenue. Split: curator leg (affiliate cut → immediate;
    ///      curator net → CDT fee buffer, G) with sacrifice folded back to
    ///      depositors; remainder → the dividend accumulator. Points ride
    ///      the gross legs (base convention).
    function _processRevenue() internal returns (uint256 arrived) {
        if (totalSupply() == 0) revert NoShares();
        uint256 held = cdt.balanceOf(address(this));
        uint256 tracked = cdtFeeBufferLedger + undistributedCdt;
        arrived = held - tracked; // tripwire invariant: held >= tracked
        if (arrived == 0) return 0;

        _applyPendingCuratorFee();
        address c = curator;
        uint256 fee = c == address(0) ? 0 : arrived.mulDiv(curatorFeeWad, WAD);
        uint256 toDepositors = arrived - fee;

        uint256 affPaid;
        uint256 curatorBuffered;
        if (fee > 0) {
            uint256 affCut = 0;
            address aff = curatorAffiliate;
            if (aff != address(0) && curatorAffiliateShareWad > 0) {
                affCut = fee.mulDiv(curatorAffiliateShareWad, WAD);
            }
            uint256 curatorNet = fee - affCut;

            address ps = registry.pointsSystem();
            if (ps != address(0) && ps.code.length == 0) revert MissingContractCode(ps);
            affPaid = _afterSacrifice(ps, aff, affCut);
            curatorBuffered = _afterSacrifice(ps, c, curatorNet);
            // Sacrificed shares boost the depositors (fold-back, the same
            // semantics as LtvDisco's own STEP 3.5).
            toDepositors += (affCut - affPaid) + (curatorNet - curatorBuffered);

            if (affPaid > 0) cdt.safeTransfer(aff, affPaid);
            if (affCut > 0) emit CuratorAffiliateFeeSettled(aff, affPaid);
            if (curatorBuffered > 0) {
                uint256 e = currentFeeEpoch();
                cdtFeeBufferByEpoch[e] += curatorBuffered;
                cdtFeeBufferLedger += curatorBuffered;
                emit CuratorFeeBuffered(e, curatorBuffered, cdtFeeBufferLedger);
            }
            emit CuratorFeeSettled(c, curatorBuffered);

            // RiskManager-class award on the GROSS legs. dollarValue = CDT
            // (≈ $1, 18dp); honest L1 skin from the base accumulator; L3
            // gain ratio = claimed CDT / managed MBRN TVL (ratio convention
            // flagged in the contract NatSpec). Best-effort.
            if (ps != address(0)) {
                uint256 ta = _managedTVL();
                if (curatorNet > 0) {
                    uint256 skinRatioWad = _curatorSkinRatioWad(ta);
                    uint256 gainRatioWad = ta == 0 ? 0 : arrived.mulDiv(WAD, ta);
                    try IPointsAwardable(ps).awardCuratorFee(
                        c, curatorNet, skinRatioWad, gainRatioWad
                    ) {} catch {}
                }
                if (affCut > 0) {
                    try IPointsAwardable(ps).awardAffiliateFee(
                        aff, affCut, PointsSystem.Class.RiskManager
                    ) {} catch {}
                }
            }
        }

        if (toDepositors > 0) {
            accCdtPerShare += toDepositors.mulDiv(ACC_PRECISION, totalSupply());
            undistributedCdt += toDepositors;
        }
        emit RevenueProcessed(arrived, curatorBuffered, affPaid, toDepositors);
        _checkBacking();
    }

    /// @notice Withdraw vested buffered CDT curator fees (FIFO; epoch E
    ///         vests once `currentFeeEpoch >= E + VESTING_EPOCHS`) — the CDT
    ///         twin of the base's `withdrawBufferedFees`.
    function withdrawBufferedCdtFees(uint256 throughEpoch)
        external
        onlyCurator
        nonReentrant
        returns (uint256 paid)
    {
        uint256 cur = currentFeeEpoch();
        if (cur < VESTING_EPOCHS) return 0;
        uint256 vestedThrough = cur - VESTING_EPOCHS;
        if (throughEpoch > vestedThrough) throughEpoch = vestedThrough;

        for (uint256 e = cdtFeeBufferHeadEpoch; e <= throughEpoch; e++) {
            uint256 bucket = cdtFeeBufferByEpoch[e];
            if (bucket > 0) {
                cdtFeeBufferByEpoch[e] = 0;
                paid += bucket;
            }
        }
        if (cdtFeeBufferHeadEpoch <= throughEpoch) cdtFeeBufferHeadEpoch = throughEpoch + 1;

        if (paid > 0) {
            cdtFeeBufferLedger -= paid;
            cdt.safeTransfer(curator, paid);
            emit BufferedCdtFeesWithdrawn(curator, paid, throughEpoch);
        }
        _checkBacking();
    }

    // =================================================================
    // Lender-points pass-through (claim own MBRN, distribute pro-rata)
    // =================================================================

    /// @notice Claim the vault's OWN Lender-class MBRN for closed `epochs`
    ///         and fold it into the pass-through accumulator. PERMISSIONLESS
    ///         (claiming can only enrich shareholders). Epochs with nothing
    ///         to claim are skipped best-effort.
    function claimLenderPoints(uint256[] calldata epochs) external nonReentrant returns (uint256 total) {
        uint256 supply = totalSupply();
        if (supply == 0) revert NoShares();
        address ps = registry.pointsSystem();
        if (ps.code.length == 0) return 0;
        for (uint256 i = 0; i < epochs.length; i++) {
            try IPointsEpochClaim(ps).claim(epochs[i], PointsSystem.Class.Lender) returns (uint256 amt) {
                total += amt;
                emit LenderPointsClaimed(epochs[i], amt);
            } catch {}
        }
        if (total > 0) {
            accMbrnPerShare += total.mulDiv(ACC_PRECISION, supply);
            undistributedLenderMbrn += total;
        }
        _checkBacking();
    }

    /// @notice Collect the caller's accrued pass-through MBRN emissions and
    ///         CDT dividends. Works after a full share exit too (accruals
    ///         are settled to `pending` on every burn).
    function collect() external nonReentrant returns (uint256 mbrnOut, uint256 cdtOut) {
        _settleUserAccruals(msg.sender);
        UserAccrual storage u = accrualOf[msg.sender];
        mbrnOut = u.pendingMbrn;
        cdtOut = u.pendingCdt;
        u.pendingMbrn = 0;
        u.pendingCdt = 0;
        if (mbrnOut > 0) {
            undistributedLenderMbrn -= mbrnOut;
            IERC20(asset()).safeTransfer(msg.sender, mbrnOut);
        }
        if (cdtOut > 0) {
            undistributedCdt -= cdtOut;
            cdt.safeTransfer(msg.sender, cdtOut);
        }
        emit Collected(msg.sender, mbrnOut, cdtOut);
        _checkBacking();
    }

    /// @notice Live claimable (settled + unsettled) pass-through balances.
    function pendingOf(address user) external view returns (uint256 mbrnPending, uint256 cdtPending) {
        UserAccrual storage u = accrualOf[user];
        uint256 bal = balanceOf(user);
        mbrnPending = u.pendingMbrn + bal.mulDiv(accMbrnPerShare - u.mbrnAccCheckpoint, ACC_PRECISION);
        cdtPending = u.pendingCdt + bal.mulDiv(accCdtPerShare - u.cdtAccCheckpoint, ACC_PRECISION);
    }

    /// @dev Settle both accumulators against a user's CURRENT balance — must
    ///      run before any balance change (wash-proofing: a mint after a
    ///      claim starts at the post-claim accumulator).
    function _settleUserAccruals(address user) internal {
        if (user == address(0)) return;
        UserAccrual storage u = accrualOf[user];
        uint256 bal = balanceOf(user);
        uint256 accM = accMbrnPerShare;
        uint256 accC = accCdtPerShare;
        if (bal > 0) {
            u.pendingMbrn += bal.mulDiv(accM - u.mbrnAccCheckpoint, ACC_PRECISION);
            u.pendingCdt += bal.mulDiv(accC - u.cdtAccCheckpoint, ACC_PRECISION);
        }
        u.mbrnAccCheckpoint = accM;
        u.cdtAccCheckpoint = accC;
    }

    /// @dev Hook both accumulators into every share mint/burn (the base
    ///      _update then checkpoints curator skin and runs the transfer
    ///      guard).
    function _update(address from, address to, uint256 value) internal override {
        _settleUserAccruals(from);
        _settleUserAccruals(to);
        super._update(from, to, value);
    }

    // =================================================================
    // Views
    // =================================================================

    /// @notice Registry listing probe (`IVaultRedemptionCapable`): an MBRN-
    ///         denominated vault holds no USD-side capital and structurally
    ///         cannot serve USDC redemptions — the engine walk must skip it.
    function redemptionCapable() external pure returns (bool) {
        return false;
    }

    function backedDenomsLength() external view returns (uint256) {
        return backedDenoms.length;
    }

    function pendingUnstakeCount() external view returns (uint256) {
        return pendingUnstakeKeys.length;
    }
}
