// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ERC4626} from "@openzeppelin/contracts/token/ERC20/extensions/ERC4626.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {AlignedVaultBase} from "./AlignedVaultBase.sol";
import {IPointsAwardable, PointsSystem} from "../PointsSystem.sol";
import {IShareTimeLedger} from "../interfaces/IShareTimeLedger.sol";

/// @dev Minimal read/write seam to the FROZEN `contracts/Transmuter.sol`. The
///      wrapper IS the depositing tranche user (HP-49 / S6): it enters/exits a
///      tranche on its OWN behalf (`recipient == effectiveUser == address(this)`)
///      and reshuffles its own junior/senior allocation with a delayed tranche
///      move: `requestTrancheUpdate` files a `TrancheMove` intent for the vault
///      (`msg.sender`), and only the vault can apply it with `executeSwitch`
///      after `switching_period` (R40 fix, owner ruling 2026-10-13). The move is
///      by value: the Transmuter burns the source shares at the source price and
///      mints that value into the target. `WithdrawAs` mirrors
///      `Transmuter.WithdrawAs` (PROPORTIONAL, CDT, PAIRED) by ABI position.
///      Selector-gated against the real Transmuter ABI
///      (scripts/selector-conformance.json).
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

    function requestTrancheUpdate(
        bytes32 fromAsset,
        bool fromJunior,
        bytes32 toAsset,
        bool toJunior,
        uint256 vt
    ) external returns (uint256 id);

    function executeSwitch(uint256 id) external;

    function cancelSwitch(uint256 id) external;

    function userTranches(address user, bytes32 asset, bool junior) external view returns (uint256);

    /// @dev The ρ-quoted, tithe-respecting claim: `stakeValue` is the CDT a full
    ///      exit pays right now, NET of the user's outstanding sacrifice tithe
    ///      (delegates to `SacrificeLedger.claimOf` when the ledger is wired).
    function previewSettledBalance(address user, bytes32 asset, bool junior)
        external
        view
        returns (uint256 vtBalance, uint256 stakeValue, uint256 pendingBurnVt);
}

/// @dev Narrow paired-redemption extension kept separate from the legacy
///      tranche-management seam so existing adapters that only manage
///      deposits/withdrawals do not falsely claim this capability.
interface ITransmuterPairedRedemption {
    /// @notice `canonicalServed` is explicit 18-decimal accounting value; it
    ///         must not be inferred from paired-asset native output.
    function redeemTrancheShares(
        bytes32 asset,
        bool junior,
        uint256 vtAmount,
        address recipient,
        uint256 minPairedOut,
        uint256 maxVaults
    ) external returns (uint256 pairedOut, uint256 trancheSharesBurned, uint256 canonicalServed);
}

/// @dev Minimal seam to the PointsSystem depositor-side surface the vault drives
///      itself: elect its OWN continuous sacrifice ratio r (the tithe knob the
///      Transmuter reads via `SacrificeLedger._liveRatio(user, Class.Lender)`),
///      and epoch-claim its OWN Lender-class MBRN for the pass-through.
interface IPointsDepositor {
    function setSacrifice(PointsSystem.Class class_, uint256 ratioWad) external;
    function claim(uint256 epoch, PointsSystem.Class class_) external returns (uint256 amount);
}

/// @title  TrancheVault  (S6 — the third aligned family template)
/// @notice The Transmuter-tranche-manager family template (S6, the FINAL stage
///         of the wrapped-family consolidation, doc §6 RULED 2026-08-23):
///         users deposit CDT into an ERC-4626 vault; the CURATOR manages the
///         vault's junior/senior tranche allocation on their behalf
///         (delayed `requestTrancheUpdate` moves), replacing the native `transmuterManagerFee`
///         that was DECLARED-BUT-DEAD and DELETED in Stage 1 (doc §3 row 4 /
///         §4 P4). GENERALIZES `LqBidderVault` — "the wrapper IS the depositing
///         tranche user" — but adds the L1-3+G alignment stack (curator role,
///         honest skin, loss bridge, fee-first-loss buffer) that the
///         zero-discretion LqBidderVault deliberately omits. PORT-ONLY — no Rust
///         analogue.
///
///         `is AlignedVaultBase`: the L1 honest time-weighted skin, the L3
///         realized-loss bridge (points forfeiture + pro-rata bond slash), the
///         curator-fee declare flow + affiliate leg, and the fee epoch/vesting
///         clock are all inherited.
///
///         ── SINGLE-TOKEN ECONOMICS (why the BASE gain flow works here) ──
///         Unlike DiscoVault (MBRN principal / CDT revenue, two tokens), the
///         Transmuter tranche is single-token: `asset() == CDT ==` the deposit
///         asset AND the appreciation currency. A tranche position is a rebasing
///         share (`stakeValue = vt × total_staked / vault_token_supply`, ρ-quoted
///         through the tithe ledger); `total_staked` rises on `addRevenue` /
///         `distributeSwapFees` (gain) and is haircut in place by the CDP
///         waterfall (loss). So realized appreciation IS a CDT gain that lands in
///         the vault on exit — the base's `_settleCuratorLeg` gain path is used
///         DIRECTLY (the VenueVault shape), NOT a parallel revenue leg. The base
///         CDT fee-first-loss buffer (G) genuinely first-loss absorbs, because the
///         loss denomination IS the buffer denomination (CDT) — no vest-only
///         degeneration (contrast DiscoVault §4 P2).
///
///         ── REALIZED-LOSS SIGNAL ──
///         `_managedTVL` uses `previewSettledBalance` (the ρ/tithe-respecting
///         claim). The Transmuter waterfall (`absorbFromJunior`/`absorbFromSenior`,
///         CDP-only) degrades `total_staked` in place, so the settled claim drops
///         — the realized principal delta at settle. `settle()`'s loss branch runs
///         the inherited bridge (buffer first-loss → `reportCuratorLoss` → pro-rata
///         `slashOnLoss`), mirroring how DiscoVault surfaced `depositLossIndex`.
///
///         ── CURATOR MANAGEMENT LEVER ──
///         Deposits enter SENIOR by default (post-onboarding senior is freely
///         exitable — the instant-liquidity leg). The curator reshuffles
///         senior↔junior via `moveToJunior`/`moveToSenior` (a delayed,
///         value-neutral tranche move: request, wait `switching_period`, then
///         `executeMove`) to chase junior yield, and
///         elects the vault's continuous sacrifice ratio r via `setVaultSacrifice`
///         (a Class.Lender election on the vault-as-depositor — distinct from the
///         curator's OWN Class.RiskManager fee-sacrifice toggle the base reads).
///
///         ── LENDER-POINTS PASS-THROUGH (template obligation, doc §6) ──
///         The Transmuter awards Lender-class weight to the DEPOSITOR address —
///         this vault — on exit-realized appreciation (`awardLenderRevenue(vault,
///         realized)`) and via the sacrifice-ledger flush. `claimLenderPoints`
///         claims the vault's own MBRN per closed epoch and folds it into a
///         MasterChef accumulator (`accMbrnPerShare`); users `collect()` their
///         pro-rata share. Accruals settle on every share mint/burn (BEFORE the
///         balance change), so a late depositor cannot capture already-claimed
///         emissions — the guarantee a rogue wrapper can only make trust-me.
///         Emissions (MBRN) are held SEPARATELY from the asset (CDT), so the
///         pass-through pot never touches the share price or the loss bridge.
contract TrancheVault is AlignedVaultBase {
    using SafeERC20 for IERC20;
    using Math for uint256;

    // =================================================================
    // Constants
    // =================================================================

    /// @dev MasterChef accumulator precision (shares carry a 1e6 virtual
    ///      offset, so 1e18 would round pro-rata slices to zero).
    uint256 internal constant ACC_PRECISION = 1e36;

    // =================================================================
    // Immutable wiring
    // =================================================================

    /// @notice The Transmuter this vault's tranche position lives in.
    ITransmuterTranche public immutable transmuter;

    /// @notice MBRN — the PointsSystem emission token for the Lender-class
    ///         pass-through. Distinct from `asset()` (CDT).
    IERC20 public immutable mbrn;

    /// @notice The collateral tranche this vault manages (asset id). The vault
    ///         holds shares on the SENIOR and/or JUNIOR side of this single
    ///         tranche; the curator reshuffles between them (bounded loop).
    bytes32 public immutable trancheAsset;

    /// @notice Factory that may attach the deterministic share-history clone.
    address public immutable factory;
    /// @notice Neutral wrapper-share history satellite. Zero only for direct
    ///         constructor fixtures outside the production factory path.
    address public shareHistory;

    // =================================================================
    // CDT backing ledger
    // =================================================================

    /// @notice Idle CDT held by the vault and owned by depositors (NEVER
    ///         `balanceOf` — donations and paired-leg exit residue stay inert).
    ///         The base's backing seam moves this ledger.
    uint256 public idleLedger;

    // =================================================================
    // Lender-points pass-through (template obligation, doc §6)
    // =================================================================

    /// @notice Lender-class MBRN emission accumulator (1e36 per-share).
    uint256 public accMbrnPerShare;
    /// @notice Claimed-but-uncollected pass-through MBRN. EXCLUDED from
    ///         `totalAssets` and from `idleLedger` — emissions belong to
    ///         shareholders individually, never to the share price.
    uint256 public undistributedLenderMbrn;

    struct UserAccrual {
        uint256 mbrnAccCheckpoint;
        uint256 pendingMbrn;
    }

    mapping(address => UserAccrual) public accrualOf;

    // =================================================================
    // Events
    // =================================================================

    event Deposited(address indexed receiver, uint256 assets, uint256 shares);
    event TrancheEntered(bool indexed junior, uint256 amount);
    event TrancheExited(bool indexed junior, uint256 vt, uint256 cdtOut);
    event TrancheMoveRequested(uint256 indexed id, bool indexed toJunior, uint256 vt);
    event TrancheMoveExecuted(uint256 indexed id);
    event TrancheMoveCancelled(uint256 indexed id);
    event VaultSacrificeSet(uint256 ratioWad);
    event AppreciationSettled(uint256 gain, uint256 curatorLeg);
    event LenderPointsClaimed(uint256 indexed epoch, uint256 amount);
    event Collected(address indexed user, uint256 mbrnOut);
    event PairedRedeemed(
        address indexed user,
        address indexed recipient,
        uint256 maxWrapperShares,
        uint256 wrapperSharesBurned,
        uint256 canonicalServed,
        uint256 pairedOut
    );

    // =================================================================
    // Errors — family-shared errors DECLARED here (base seam pattern:
    // `TrancheVault.<Error>.selector` resolves) + tranche-specific ones.
    // =================================================================

    error NotOwner();
    error NotCurator();
    error SharesNotTransferable();
    error CuratorFeeTooHigh();
    error ReceiverMustBeSender();
    error HeldLedgerMismatch(uint256 held, uint256 tracked);
    error InsufficientIdle(uint256 want, uint256 have);
    error InsufficientTrancheShares(bool junior, uint256 want, uint256 have);
    error NoShares();
    error PairedRedemptionSlippageExceeded(uint256 pairedOut, uint256 minPairedOut);
    error PairedRedemptionAccountingMismatch(uint256 target, uint256 canonicalServed);
    error PairedRedemptionSeniorClaimMismatch(uint256 seniorClaimPre, uint256 seniorClaimPost, uint256 canonicalServed);
    error PairedRedemptionBurnExceedsMax(uint256 burned, uint256 maximum);
    error NotFactory(address caller);
    error ShareHistoryAlreadySet();
    error InvalidShareHistory(address history);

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
        address cdt; // vault asset == Transmuter deposit asset
        string name;
        string symbol;
        address registry;
        address transmuter;
        address mbrn;
        bytes32 trancheAsset;
    }

    constructor(CoreParams memory p) AlignedVaultBase(p.owner, IERC20(p.cdt), p.name, p.symbol, p.registry) {
        if (p.transmuter == address(0) || p.mbrn == address(0)) revert ZeroAddress();
        transmuter = ITransmuterTranche(p.transmuter);
        mbrn = IERC20(p.mbrn);
        trancheAsset = p.trancheAsset;
        factory = msg.sender;
        // The vault pulls its own CDT into the tranche on every entry.
        IERC20(p.cdt).forceApprove(p.transmuter, type(uint256).max);
    }

    /// @notice Factory-only, set-once attachment of the deterministic history
    ///         clone. No shares exist during factory construction, so the first
    ///         subsequent mint is always the first ownership checkpoint.
    function setShareHistory(address history) external {
        if (msg.sender != factory) revert NotFactory(msg.sender);
        if (shareHistory != address(0)) revert ShareHistoryAlreadySet();
        if (history.code.length == 0 || IShareTimeLedger(history).vault() != address(this)) {
            revert InvalidShareHistory(history);
        }
        shareHistory = history;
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

    function transferFrom(address, address, uint256) public pure override(ERC20, IERC20) returns (bool) {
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
    ///      ledger, on BOTH tokens. `>=` tolerates donations and paired-leg
    ///      exit residue (not booked anywhere). The curator fee buffer
    ///      (`feeBufferLedger`) is CDT held-but-excluded until it first-loss
    ///      absorbs or vests.
    function _checkBacking() internal view override {
        uint256 cdtHeld = IERC20(asset()).balanceOf(address(this));
        uint256 cdtTracked = idleLedger + feeBufferLedger;
        if (cdtHeld < cdtTracked) revert HeldLedgerMismatch(cdtHeld, cdtTracked);
        uint256 mbrnHeld = mbrn.balanceOf(address(this));
        if (mbrnHeld < undistributedLenderMbrn) {
            revert HeldLedgerMismatch(mbrnHeld, undistributedLenderMbrn);
        }
    }

    // =================================================================
    // totalAssets = idle + Σ ρ-quoted tranche claim (senior + junior)
    // =================================================================

    /// @notice Managed CDT: idle + the ρ/tithe-respecting settled claim on both
    ///         tranche sides (`previewSettledBalance` — the same value a full
    ///         exit pays, net of any sacrifice tithe). The Lender-points pot and
    ///         donations are excluded by construction.
    function totalAssets() public view override returns (uint256) {
        return idleLedger + _sidePosition(false) + _sidePosition(true);
    }

    /// @dev ρ-quoted CDT value of the vault's position on one tranche side.
    function _sidePosition(bool junior) internal view returns (uint256) {
        (, uint256 stakeValue,) = transmuter.previewSettledBalance(address(this), trancheAsset, junior);
        return stakeValue;
    }

    // =================================================================
    // Deposit / withdraw — enter senior, exit senior (instant-liquidity leg)
    // =================================================================

    /// @dev Pull CDT (super), then stake it into the SENIOR tranche. The wrapper
    ///      IS the depositing user (`recipient == address(this)`). Deposits are
    ///      principal-neutral (baseline lifts, not a curator gain).
    function _deposit(address caller, address receiver, uint256 assets, uint256 shares) internal override nonReentrant {
        if (receiver != caller) revert ReceiverMustBeSender();
        super._deposit(caller, receiver, assets, shares); // pulls CDT → vault, mints shares
        idleLedger += assets;
        _baselineAdd(assets);
        _enterTranche(false, assets);
        _checkBacking();
        emit Deposited(receiver, assets, shares);
    }

    /// @dev Exit enough SENIOR tranche shares to realize `assets` CDT, then pay
    ///      out (super). Withdrawals are principal-neutral (baseline lowers).
    function _withdraw(address caller, address receiver, address owner_, uint256 assets, uint256 shares)
        internal
        override
        nonReentrant
    {
        if (receiver != caller || owner_ != caller) revert ReceiverMustBeSender();
        if (assets > idleLedger) _gatherCdt(assets - idleLedger);
        if (assets > idleLedger) revert InsufficientIdle(assets, idleLedger);
        idleLedger -= assets;
        _baselineSub(assets);
        super._withdraw(caller, receiver, owner_, assets, shares);
        _checkBacking();
    }

    /// @notice Bounded to instant liquidity: idle + the SENIOR position
    ///         (post-onboarding senior is freely exitable; junior rides the
    ///         switching-intent cooldown and is NOT counted as instant). A
    ///         request never burns more shares than the vault can serve now
    ///         (DeploymentVaultBase H11 precedent).
    function maxWithdraw(address owner_) public view override returns (uint256) {
        uint256 claim = convertToAssets(balanceOf(owner_));
        uint256 liquid = idleLedger + _sidePosition(false);
        return claim < liquid ? claim : liquid;
    }

    function maxRedeem(address owner_) public view override returns (uint256) {
        uint256 bal = balanceOf(owner_);
        uint256 maxA = maxWithdraw(owner_);
        if (convertToAssets(bal) <= maxA) return bal;
        return convertToShares(maxA);
    }

    /// @notice Redeem up to `maxWrapperShares` of the caller's SENIOR-backed
    ///         wrapper claim for the Transmuter's paired asset. The caller may
    ///         only pay itself; standard CDT `withdraw`/`redeem` remain the
    ///         ERC-4626 path and junior liquidity is intentionally excluded.
    /// @dev Wrapper shares burn only after the Transmuter reports explicit
    ///      canonical service. Transmuter share representability can make the
    ///      senior claim fall by more than that service, so the burn and
    ///      baseline debit use the observed pre/post senior-claim decrease.
    ///      The ceil inverse uses the same pre-call OZ virtual-asset/share
    ///      snapshot as `previewRedeem`, so a partial fill cannot consume more
    ///      than the caller authorized.
    function redeemForPaired(uint256 maxWrapperShares, address recipient, uint256 minPairedOut, uint256 maxVaults)
        external
        nonReentrant
        returns (uint256 pairedOut, uint256 wrapperSharesBurned, uint256 canonicalServed)
    {
        address user = msg.sender;
        if (recipient != user) revert ReceiverMustBeSender();
        uint256 userShares = balanceOf(user);
        if (maxWrapperShares > userShares) {
            revert ERC4626ExceededMaxRedeem(user, maxWrapperShares, userShares);
        }

        uint256 assetsPre = totalAssets();
        uint256 supplyPre = totalSupply();
        uint256 target = previewRedeem(maxWrapperShares);
        uint256 seniorNet = _sidePosition(false);
        if (target > seniorNet) target = seniorNet;
        if (target == 0) {
            if (minPairedOut != 0) revert PairedRedemptionSlippageExceeded(0, minPairedOut);
            emit PairedRedeemed(user, recipient, maxWrapperShares, 0, 0, 0);
            return (0, 0, 0);
        }

        uint256 seniorShares = transmuter.userTranches(address(this), trancheAsset, false);
        uint256 trancheSharesToRedeem = target.mulDiv(seniorShares, seniorNet);
        if (trancheSharesToRedeem == 0) {
            if (minPairedOut != 0) revert PairedRedemptionSlippageExceeded(0, minPairedOut);
            emit PairedRedeemed(user, recipient, maxWrapperShares, 0, 0, 0);
            return (0, 0, 0);
        }

        (pairedOut,, canonicalServed) = ITransmuterPairedRedemption(address(transmuter))
            .redeemTrancheShares(trancheAsset, false, trancheSharesToRedeem, recipient, minPairedOut, maxVaults);
        if (pairedOut < minPairedOut) {
            revert PairedRedemptionSlippageExceeded(pairedOut, minPairedOut);
        }
        if (canonicalServed > target) {
            revert PairedRedemptionAccountingMismatch(target, canonicalServed);
        }
        uint256 seniorClaimPost = _sidePosition(false);
        if (seniorClaimPost > seniorNet || seniorNet - seniorClaimPost < canonicalServed) {
            revert PairedRedemptionSeniorClaimMismatch(seniorNet, seniorClaimPost, canonicalServed);
        }
        uint256 seniorClaimDecrease = seniorNet - seniorClaimPost;
        if (seniorClaimDecrease == 0) {
            emit PairedRedeemed(user, recipient, maxWrapperShares, 0, 0, pairedOut);
            return (pairedOut, 0, 0);
        }

        wrapperSharesBurned =
            seniorClaimDecrease.mulDiv(supplyPre + 10 ** _decimalsOffset(), assetsPre + 1, Math.Rounding.Ceil);
        if (wrapperSharesBurned > maxWrapperShares || wrapperSharesBurned > userShares) {
            revert PairedRedemptionBurnExceedsMax(wrapperSharesBurned, maxWrapperShares);
        }
        _baselineSub(seniorClaimDecrease);
        _burn(user, wrapperSharesBurned);
        _checkBacking();
        emit PairedRedeemed(user, recipient, maxWrapperShares, wrapperSharesBurned, canonicalServed, pairedOut);
    }

    // =================================================================
    // Curator management (junior/senior allocation + sacrifice-r)
    // =================================================================

    /// @notice Request a move of `vt` vault-tokens from SENIOR to JUNIOR of the
    ///         managed tranche (chase junior yield). Files a Transmuter
    ///         `TrancheMove` intent; nothing moves until `executeMove` after
    ///         `switching_period` (R40 fix — no instant tranche move exists).
    ///         Curator-only. Returns the Transmuter intent id.
    function moveToJunior(uint256 vt) external onlyCurator nonReentrant returns (uint256 id) {
        id = _requestMove(true, vt);
    }

    /// @notice Request a move of `vt` vault-tokens from JUNIOR back to SENIOR
    ///         (restore instant-liquidity headroom). Delayed like
    ///         `moveToJunior`. Curator-only.
    function moveToSenior(uint256 vt) external onlyCurator nonReentrant returns (uint256 id) {
        id = _requestMove(false, vt);
    }

    /// @notice Apply a requested move once its wait has elapsed. The Transmuter
    ///         burns the source shares at the source price and mints that value
    ///         into the target, so TVL is unchanged (up to mint rounding).
    ///         Only the vault owns the intent, so only the curator drives it.
    function executeMove(uint256 id) external onlyCurator nonReentrant {
        transmuter.executeSwitch(id);
        emit TrancheMoveExecuted(id);
        _checkBacking();
    }

    /// @notice Cancel a pending move. Curator-only.
    function cancelMove(uint256 id) external onlyCurator nonReentrant {
        transmuter.cancelSwitch(id);
        emit TrancheMoveCancelled(id);
    }

    /// @dev File a move of `vt` shares from `!toJunior` to `toJunior`. Value-
    ///      based on execution, so a sacrifice tithe debt on the source is
    ///      settled like an exit (no `d > 0` revert any more).
    function _requestMove(bool toJunior, uint256 vt) internal returns (uint256 id) {
        if (vt == 0) return 0;
        uint256 have = transmuter.userTranches(address(this), trancheAsset, !toJunior);
        if (vt > have) revert InsufficientTrancheShares(!toJunior, vt, have);
        id = transmuter.requestTrancheUpdate(trancheAsset, !toJunior, trancheAsset, toJunior, vt);
        emit TrancheMoveRequested(id, toJunior, vt);
    }

    /// @notice Elect the vault-as-depositor's continuous sacrifice ratio r (WAD)
    ///         for its Transmuter tranche yield — a Class.Lender election read by
    ///         `SacrificeLedger._liveRatio`. Gives up (r)× of the tranche's yield
    ///         (it stays in the pool, boosting co-depositors) for (1+r)× Lender
    ///         points, which flow through this vault's pass-through. DISTINCT from
    ///         the curator's OWN Class.RiskManager fee-sacrifice toggle the base
    ///         reads at settle. Curator-only.
    function setVaultSacrifice(uint256 ratioWad) external onlyCurator {
        address ps = registry.pointsSystem();
        if (ps != address(0)) {
            IPointsDepositor(ps).setSacrifice(PointsSystem.Class.Lender, ratioWad);
        }
        emit VaultSacrificeSet(ratioWad);
    }

    // =================================================================
    // Realized-appreciation settle (the base gain + loss legs over the tranche)
    // =================================================================

    /// @notice PERMISSIONLESS. Recognize the tranche position's realized delta
    ///         since the last settle and run the inherited alignment legs:
    ///         - GAIN (`total_staked` rose via revenue): the curator fee =
    ///           `curatorFeeWad × gain` is gathered into idle (by exiting senior
    ///           shares — which also realizes the vault's Lender points) and paid
    ///           through the base `_settleCuratorLeg` (affiliate leg + sacrifice
    ///           fold-back + fee-first-loss buffer G + honest-skin award). The
    ///           depositor remainder simply stays in backing (share price).
    ///         - LOSS (waterfall haircut): the base loss bridge (buffer first-loss
    ///           → `reportCuratorLoss` forfeiture → pro-rata `slashOnLoss`),
    ///           gated by the implicit HWM so the same depth cannot re-report.
    function settle() external nonReentrant {
        _applyPendingCuratorFee();
        uint256 ta = _managedTVL();

        if (ta < lastSettledAssets) {
            uint256 floor_ = lossFloorAssets;
            uint256 refAssets = floor_ != 0 && floor_ < lastSettledAssets ? floor_ : lastSettledAssets;
            if (ta < refAssets) _handleRealizedLoss(ta, refAssets);
            return;
        }

        uint256 gain = ta - lastSettledAssets;
        if (gain == 0) return;

        uint256 curatorPay = curator == address(0) ? 0 : gain.mulDiv(curatorFeeWad, WAD);
        if (curatorPay == 0) {
            // Gain recognized; no fee owed. Recovery above the HWM retires the
            // recognized-loss floor.
            lastSettledAssets = ta;
            delete lossFloorAssets;
            emit AppreciationSettled(gain, 0);
            return;
        }

        // Gather the fee into idle by exiting senior shares (realized ⇒ payable).
        // Best-effort: if senior is thin/in-onboarding, we pay what we gathered
        // (the leg is never allowed to brick this permissionless settle).
        if (curatorPay > idleLedger) _gatherCdt(curatorPay - idleLedger);
        uint256 curatorActual = curatorPay < idleLedger ? curatorPay : idleLedger;
        if (curatorActual > 0) _settleCuratorLeg(curatorActual, ta, gain);

        lastSettledAssets = _managedTVL();
        delete lossFloorAssets; // gain settle == recovered above the HWM
        emit AppreciationSettled(gain, curatorActual);
        _checkBacking();
    }

    // =================================================================
    // Lender-points pass-through (claim own MBRN, distribute pro-rata)
    // =================================================================

    /// @notice Claim the vault's OWN Lender-class MBRN for closed `epochs` and
    ///         fold it into the pass-through accumulator. PERMISSIONLESS
    ///         (claiming can only enrich shareholders). Epochs with nothing to
    ///         claim are skipped best-effort.
    function claimLenderPoints(uint256[] calldata epochs) external nonReentrant returns (uint256 total) {
        uint256 supply = totalSupply();
        if (supply == 0) revert NoShares();
        address ps = registry.pointsSystem();
        if (ps.code.length == 0) return 0;
        for (uint256 i = 0; i < epochs.length; i++) {
            try IPointsDepositor(ps).claim(epochs[i], PointsSystem.Class.Lender) returns (uint256 amt) {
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

    /// @notice Collect the caller's accrued pass-through MBRN emissions. Works
    ///         after a full share exit too (accruals settle to `pending` on
    ///         every burn).
    function collect() external nonReentrant returns (uint256 mbrnOut) {
        _settleUserAccruals(msg.sender);
        UserAccrual storage u = accrualOf[msg.sender];
        mbrnOut = u.pendingMbrn;
        u.pendingMbrn = 0;
        if (mbrnOut > 0) {
            undistributedLenderMbrn -= mbrnOut;
            mbrn.safeTransfer(msg.sender, mbrnOut);
        }
        emit Collected(msg.sender, mbrnOut);
        _checkBacking();
    }

    /// @notice Live claimable (settled + unsettled) pass-through MBRN.
    function pendingOf(address user) external view returns (uint256 mbrnPending) {
        UserAccrual storage u = accrualOf[user];
        uint256 bal = balanceOf(user);
        mbrnPending = u.pendingMbrn + bal.mulDiv(accMbrnPerShare - u.mbrnAccCheckpoint, ACC_PRECISION);
    }

    /// @dev Settle the accumulator against a user's CURRENT balance — must run
    ///      before any balance change (wash-proofing: a mint after a claim
    ///      starts at the post-claim accumulator).
    function _settleUserAccruals(address user) internal {
        if (user == address(0)) return;
        UserAccrual storage u = accrualOf[user];
        uint256 bal = balanceOf(user);
        uint256 accM = accMbrnPerShare;
        if (bal > 0) {
            u.pendingMbrn += bal.mulDiv(accM - u.mbrnAccCheckpoint, ACC_PRECISION);
        }
        u.mbrnAccCheckpoint = accM;
    }

    /// @dev Hook the accumulator into every share mint/burn (the base `_update`
    ///      then checkpoints curator skin and runs the transfer guard).
    function _update(address from, address to, uint256 value) internal override {
        _settleUserAccruals(from);
        _settleUserAccruals(to);
        super._update(from, to, value);
        address history = shareHistory;
        if (history != address(0)) {
            // Shares are non-transferable, so every reachable update has one
            // nonzero participant (mint or burn). Record post-state absolutes;
            // the satellite integrates the old balance up to this timestamp.
            address user = from == address(0) ? to : from;
            IShareTimeLedger(history).onShareSet(user, balanceOf(user), totalSupply());
        }
    }

    // =================================================================
    // Internal tranche helpers
    // =================================================================

    /// @dev Stake `amount` idle CDT into `junior` side of the managed tranche.
    function _enterTranche(bool junior, uint256 amount) internal {
        if (amount == 0) return;
        if (amount > idleLedger) revert InsufficientIdle(amount, idleLedger);
        (bytes32[] memory a, bool[] memory j, uint256[] memory v) = _single(junior, amount);
        transmuter.enterVault(address(this), amount, 0, a, j, v, bytes32(0));
        idleLedger -= amount; // CDT moved out of the vault into the tranche
        emit TrancheEntered(junior, amount);
    }

    /// @dev Exit enough SENIOR tranche shares to realize at least `wantAssets`
    ///      CDT, crediting `idleLedger` by the CDT actually received. Best-effort
    ///      shape (matches LqBidderVault): `WithdrawAs.CDT` is a preference, a
    ///      CDT-thin pool may settle part in the paired leg (which lands as an
    ///      untracked balance — donation-inert, forwarded by a future
    ///      composition-redeem, NOT booked into idle here).
    function _gatherCdt(uint256 wantAssets) internal {
        if (wantAssets == 0) return;
        uint256 shares = transmuter.userTranches(address(this), trancheAsset, false);
        if (shares == 0) return;
        (uint256 vtBal, uint256 stakeValue,) = transmuter.previewSettledBalance(address(this), trancheAsset, false);
        if (vtBal == 0 || stakeValue == 0) return;

        // vt to burn = ceil(wantAssets × vtBal / stakeValue), clamped to holdings.
        uint256 vt = wantAssets.mulDiv(vtBal, stakeValue, Math.Rounding.Ceil);
        if (vt > shares) vt = shares;
        if (vt == 0) return;

        IERC20 c = IERC20(asset());
        uint256 pre = c.balanceOf(address(this));
        (bytes32[] memory a, bool[] memory j, uint256[] memory v) = _single(false, vt);
        transmuter.exitVault(address(this), address(this), a, j, v, ITransmuterTranche.WithdrawAs.CDT);
        uint256 credited = c.balanceOf(address(this)) - pre;
        idleLedger += credited;
        emit TrancheExited(false, vt, credited);
    }

    function _single(bool junior, uint256 amount)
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

    // =================================================================
    // Views
    // =================================================================

    /// @notice Registry listing probe (`IVaultRedemptionCapable`): a
    ///         CDT-denominated vault holds no USD-side capital and structurally
    ///         cannot serve USDC redemptions — the engine walk must skip it.
    ///         (The registry's `asset()==cdt` fallback reaches the same verdict;
    ///         this makes the intent explicit.)
    function redemptionCapable() external pure returns (bool) {
        return false;
    }

    /// @notice ρ-quoted CDT value of the SENIOR position (instant-liquidity leg).
    function seniorPosition() external view returns (uint256) {
        return _sidePosition(false);
    }

    /// @notice ρ-quoted CDT value of the JUNIOR position.
    function juniorPosition() external view returns (uint256) {
        return _sidePosition(true);
    }

    /// @notice Raw vault-token share count on one tranche side.
    function trancheShares(bool junior) external view returns (uint256) {
        return transmuter.userTranches(address(this), trancheAsset, junior);
    }
}
