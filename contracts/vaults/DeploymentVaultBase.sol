// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ERC4626Upgradeable} from
    "@openzeppelin/contracts-upgradeable/token/ERC20/extensions/ERC4626Upgradeable.sol";
import {ERC20Upgradeable} from
    "@openzeppelin/contracts-upgradeable/token/ERC20/ERC20Upgradeable.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuardTransient} from
    "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {UpgradeDelay} from "../lib/UpgradeDelay.sol";
import {IDeploymentVault} from "../interfaces/IDeploymentVault.sol";
import {ICarryCoverage} from "../interfaces/ICarryCoverage.sol";
import {ISellWallRouter} from "../interfaces/ISellWallRouter.sol";
import {MembraneConstants} from "../lib/Constants.sol";

/// @dev Minimal in-repo Transmuter surface (vendored contract — no L0 pin
///      needed). The vault only ever swaps paired→CDT (the permissionless
///      direction) and reads the live STEP-4 liquidity bound.
interface ITransmuterVaultView {
    function transmute(bool cdtIn, uint256 amount, address recipient)
        external
        returns (uint256 received, uint256 fee);
    function seniorRefillEscrow() external view returns (uint256);
    function cumulativePairedDeposited() external view returns (uint256);
    function cumulativePairedSwappedIn() external view returns (uint256);
}

/// @dev Minimal in-repo slice of `UniswapV3SellWallRouter` for reward sales:
///      the oracle quote and the PULL-based, permissionless sale. Both revert
///      on an unsafe oracle or an unconfigured token.
interface ISellWallQuote {
    function expectedCdtFor(address tokenIn, uint256 amountIn) external view returns (uint256);
    function sellToCdtFrom(address tokenIn, uint256 amountIn, uint256 minCdtOut)
        external
        returns (uint256 cdtOut);
}

/// @dev Minimal in-repo CDP surface for RepayCdp intents.
interface ICdpRepayMin {
    function repay(uint256 positionId, address positionOwner, uint256 amount, bytes32 borrowAsset)
        external;
}

/// @dev Minimal in-repo CDP surface for the R4 coverage auto-poke. Both
///      members are permissionless on Cdp (`accrue` is
///      `external nonReentrant notFrozen`, Cdp.sol:2359; the stamp is a
///      public mapping getter, Cdp.sol:603).
interface ICdpAccruePoke {
    /// @notice owner => venue => positionId claiming that venue's coverage
    ///         (0 = unclaimed).
    function venueCoverageClaimedBy(address owner_, address venue)
        external
        view
        returns (uint256);
    function accrue(address positionOwner, uint256[] calldata positionIds) external;
}

/// @title  DeploymentVaultBase
/// @notice Abstract EIP-4626 deployment vault per AUTONOMOUS_COLLATERAL
///         §11.8: user deposits (USDC or CDT) deploy into ONE external
///         yield venue via four variant hooks; the LiquidationEngine
///         unwinds through `repayUserDebt`. Non-transferable shares;
///         creator-owned behind a delayed-UUPS proxy (UpgradeDelay).
/// @dev    Quint: specs/quint/solidity_lift/deployment_vault.qnt.
///         REENTRANCY: every state-mutating external is `nonReentrant` —
///         the Phase N.0 onlyX carve-out never applies here because every
///         mutator calls untrusted external code (venue / transmuter /
///         router), and the LE wraps its calls in gas-metered try/catch so
///         a guard revert degrades to a venue ban, never a cascade
///         deadlock. Views degrade to conservative values while entered.
abstract contract DeploymentVaultBase is
    ERC4626Upgradeable,
    UpgradeDelay,
    ReentrancyGuardTransient,
    IDeploymentVault,
    ICarryCoverage
{
    using SafeERC20 for IERC20;
    using Math for uint256;

    // =================================================================
    // Constants (port-immutable)
    // =================================================================

    uint16 internal constant BUFFER_MIN_BPS = 200; // 2%
    uint16 internal constant BUFFER_MAX_BPS = 2500; // 25%
    uint16 internal constant MAX_KEEPER_FEE_BPS = 500; // 5%
    uint256 internal constant MAX_INTENT_BATCH = 10;
    uint256 internal constant MIN_CHECKPOINT_INTERVAL = 1 hours;
    uint256 internal constant DIVEST_TRIGGER_WINDOW = 24 hours;
    uint256 internal constant MAX_CHECKPOINTS = 96;
    /// @dev Gas cap on every external VIEW probe (venue liquidity/total).
    ///      Keeps `retrievableCdt` inside Cdp.VENUE_VIEW_GAS_LIMIT (150k)
    ///      even against a gas-griefing venue.
    uint256 internal constant EXT_VIEW_GAS = 40_000;
    /// @dev Gas reserved for our own bookkeeping after the venue withdraw
    ///      inside `repayUserDebt` (Cdp.VENUE_CALL_GAS_LIMIT envelope).
    uint256 internal constant REPAY_RESERVE_GAS = 150_000;
    /// @dev R4: gas cap on the best-effort `Cdp.accrue` poke fired ahead of a
    ///      user withdraw/redeem. Capped, not uncapped, precisely so the poke
    ///      can NEVER block a withdrawal: an uncapped call that OOGs consumes
    ///      63/64 of the remaining gas and leaves the caller unable to finish
    ///      even though `catch` ran. Sized well above a single-position
    ///      accrual (which is bounded by MAX_DEPLOYMENT_VENUES_PER_POSITION=3
    ///      coverage reads at Cdp.VENUE_VIEW_GAS_LIMIT=150k each, plus one
    ///      Debt write) while leaving room for the withdraw itself.
    uint256 internal constant ACCRUE_POKE_GAS = 800_000;
    /// @dev Max shortfall of a reward sale vs its oracle value (bps). The
    ///      router's own floor is 90% loose ON PURPOSE, for the liquidation
    ///      sell wall (owner ruling 2026-10-28). A reward sale is never
    ///      urgent — a refused sale retries on a later crank — so it carries
    ///      its own tight floor. Board Q26-V1.
    uint256 internal constant REWARD_SALE_TOLERANCE_BPS = 300; // 3%

    // =================================================================
    // Storage
    // =================================================================

    /// @notice Protocol CDT token. If `asset() == address(cdt)` this is a
    ///         CDT vault and no Transmuter conversion path exists.
    IERC20 public cdt;
    ITransmuterVaultView public transmuter; // zero for CDT vaults
    address public liquidationEngine;
    address public cdpContract;
    ISellWallRouter public sellWallRouter;

    /// @notice Internal ledgers — NEVER `balanceOf` (donations stay inert
    ///         to the exchange rate and to `retrievableCdt`).
    uint256 public idleLedger; // deposit-token units
    uint256 public cdtBufferLedger; // CDT units (== deposit token for CDT vaults: unused)

    uint16 public bufferBps; // buffer target, bps of totalAssets
    uint16 public bufferCdtBps; // CDT slice of the buffer (USDC vaults)
    bool public divested;
    bool public depositsPaused;
    uint64 public probeFailedSince; // 0 ⇒ healthy

    /// @dev Cached venue valuation for revert-free views when the venue's
    ///      own view bricks (§11.8.7 conservative-degrade).
    uint256 public lastVenueTotal;

    struct Checkpoint {
        uint192 rate; // assets-per-1e18-shares
        uint64 timestamp;
    }

    Checkpoint[MAX_CHECKPOINTS] internal _checkpoints; // ring buffer
    uint256 public checkpointHead; // next write slot
    uint256 public checkpointCount;
    uint64 public lastCheckpointAt;

    mapping(address => YieldIntent) public intents;

    /// @notice Carry-spine cost-basis ledger (CS-1, docs/CARRY-SPINE-DESIGN.md
    ///         §2): per-user DEPOSITED PRINCIPAL in deposit-token units
    ///         (== CDT value 1:1, peg-book). Deposits add the asset amount,
    ///         withdrawals/recalls subtract (floored at zero). NEVER includes
    ///         yield — the cap in `coverageOf` is what stops a marked-up venue
    ///         quote from minting zero-rating coverage (HP-38b).
    /// @dev    Appended at the END of the base storage block. Child variants
    ///         (DeploymentVault4626/AaveV3/USDe/...) shift down one slot; that
    ///         is acceptable pre-mainnet — every clone is redeployed fresh from
    ///         the factory, there is no live layout to preserve.
    mapping(address => uint256) public depositPrincipal;

    // =================================================================
    // Errors
    // =================================================================

    error NotLiquidationEngine();
    error OnlySelf();
    error SharesNotTransferable();
    error ReceiverMustBeSender();
    error DepositsArePaused();
    error VaultDivested();
    error BufferOutOfBounds(uint16 bps);
    error KeeperFeeTooHigh(uint16 bps);
    error BatchTooLarge(uint256 len);
    error CheckpointTooSoon(uint256 secondsSince);
    error DivestTriggerNotMet();
    error NotDivested();
    error ZeroAddress();
    error InvariantViolation_LedgerExceedsBalance();
    error InvariantViolation_BufferBounds();
    error InvariantViolation_CheckpointOrder();
    error InvariantViolation_RateRegressed(uint256 pre, uint256 post);

    // =================================================================
    // Modifiers
    // =================================================================

    modifier onlyLiquidationEngine() {
        if (msg.sender != liquidationEngine) revert NotLiquidationEngine();
        _;
    }

    /// @dev R4 coverage auto-poke. Settles the owner's covered interest window
    ///      at the CURRENT (pre-withdraw) coverage before the withdraw shrinks
    ///      it.
    ///
    ///      Why it must run OUTSIDE `nonReentrant`: `coverageOf` returns 0
    ///      while this vault's guard is entered (read-only-reentrancy
    ///      charge-side fallback, see `coverageOf` below). A poke fired from
    ///      inside the guard would therefore report ZERO coverage and stamp
    ///      `coveredAtLastAccrual = 0` — strictly WORSE than doing nothing.
    ///      Declaring this modifier ahead of `nonReentrant` runs it before the
    ///      guard is set, so Cdp reads the real coverage.
    ///
    ///      Reentrancy: safe. The callee is `cdpContract`, wired once by the
    ///      factory at initialize (never user-supplied), and `Cdp.accrue` is
    ///      itself `nonReentrant`. Everything reachable from it is either a
    ///      `view` (STATICCALL — factory `canonicalVenue`, venue `coverageOf`,
    ///      SystemDiscounts, Oracle: cannot write state, cannot move tokens)
    ///      or the single non-view `Debt.recordAccruedInterest`, which is
    ///      `onlyCdp` and makes no further external calls. No path re-enters
    ///      this vault mutably. And because the poke is the FIRST statement of
    ///      the call, no vault state has been read or cached yet, so even a
    ///      hypothetical re-entry has no stale value to exploit — every read
    ///      below happens afterwards, under the guard.
    modifier pokeCoverageAccrual(address owner_) {
        _pokeCoverageAccrual(owner_);
        _;
    }

    /// @dev Rate-assurance (§11.8.7): user-facing share ops may only move
    ///      the exchange rate in the pool's favor (± rounding slack).
    modifier rateAssured() {
        uint256 pre = _rate();
        _;
        uint256 post = _rate();
        if (post + 2 < pre) revert InvariantViolation_RateRegressed(pre, post);
        _checkInvariants();
    }

    // =================================================================
    // Initializer (called by the factory through the proxy)
    // =================================================================

    /// @notice Core wiring, assembled by the factory (§11.8.1).
    struct CoreParams {
        address owner; // the instantiator
        address asset; // USDC or CDT
        string name;
        string symbol;
        address cdt;
        address transmuter; // zero for CDT vaults
        address liquidationEngine;
        address cdpContract;
        address sellWallRouter;
    }

    // solhint-disable-next-line func-name-mixedcase
    function __DeploymentVaultBase_init(CoreParams calldata p) internal onlyInitializing {
        if (p.asset == address(0) || p.cdt == address(0)) revert ZeroAddress();
        if (p.liquidationEngine == address(0)) revert ZeroAddress();
        // Non-CDT vaults MUST have a conversion path.
        if (p.asset != p.cdt && p.transmuter == address(0)) revert ZeroAddress();
        __ERC20_init(p.name, p.symbol);
        __ERC4626_init(IERC20(p.asset));
        __UpgradeDelay_init(p.owner);
        cdt = IERC20(p.cdt);
        transmuter = ITransmuterVaultView(p.transmuter);
        liquidationEngine = p.liquidationEngine;
        cdpContract = p.cdpContract;
        sellWallRouter = ISellWallRouter(p.sellWallRouter);
        bufferBps = 500; // 5% default
        bufferCdtBps = 5000; // half the buffer pre-converted (USDC vaults)
    }

    // =================================================================
    // Venue hooks (variant-implemented)
    // =================================================================

    /// @dev Push `amount` of deposit token into the venue. Reverts bubble.
    function _venueDeposit(uint256 amount) internal virtual;

    /// @dev Pull up to `amount` of deposit token from the venue. MUST
    ///      return the balance-delta actually received (never a preview).
    function _venueWithdraw(uint256 amount) internal virtual returns (uint256 received);

    /// @dev Instantly-withdrawable deposit token in the venue. View.
    function _venueLiquid() internal view virtual returns (uint256);

    /// @dev Total deposit-token value held in the venue. View.
    function _venueTotal() internal view virtual returns (uint256);

    /// @dev Claim venue reward tokens to the vault. Default: none.
    function _claimRewards()
        internal
        virtual
        returns (address[] memory tokens, uint256[] memory amounts)
    {}

    /// @dev Venue-imposed deposit headroom (type(uint256).max = unbounded).
    function _venueDepositCapacity() internal view virtual returns (uint256) {
        return type(uint256).max;
    }

    /// @dev Variant hook (owner ruling: autostart unstake). Called from
    ///      `_refillBuffer` with the buffer shortfall the LIQUID venue could
    ///      NOT satisfy, so a variant with a delayed-exit regime (e.g. sUSDe
    ///      cooldown) can kick off its unstake in the same tx. Default no-op:
    ///      synchronous-recall venues (Aave / Yearn / plain 4626) are already
    ///      served by the pull above. Implementations MUST be best-effort and
    ///      MUST NOT revert the user's withdrawal.
    function _onBufferShortfall(uint256 unmet) internal virtual {}

    // =================================================================
    // Safe (gas-capped, revert-free) venue views
    // =================================================================

    function _venueLiquidSafe() internal view returns (uint256) {
        try this.extVenueLiquid{gas: EXT_VIEW_GAS}() returns (uint256 v) {
            return v;
        } catch {
            return 0; // conservative: unreadable venue counts as illiquid
        }
    }

    function _venueTotalSafe() internal view returns (uint256) {
        try this.extVenueTotal{gas: EXT_VIEW_GAS}() returns (uint256 v) {
            return v;
        } catch {
            return lastVenueTotal; // conservative-degrade (§11.8.7)
        }
    }

    /// @dev External self-call shims so the hooks can be gas-capped +
    ///      try/caught from view context. Not part of the public API.
    function extVenueLiquid() external view returns (uint256) {
        return _venueLiquid();
    }

    function extVenueTotal() external view returns (uint256) {
        return _venueTotal();
    }

    // =================================================================
    // ERC-4626 overrides — non-transferable shares, ledger accounting
    // =================================================================

    /// @dev Mint/burn only (§11.8.1).
    function _update(address from, address to, uint256 value)
        internal
        override(ERC20Upgradeable)
    {
        if (from != address(0) && to != address(0)) revert SharesNotTransferable();
        super._update(from, to, value);
    }

    /// @dev No allowances: kills every approve-based cross-user vector.
    function approve(address, uint256)
        public
        pure
        override(ERC20Upgradeable, IERC20)
        returns (bool)
    {
        revert SharesNotTransferable();
    }

    function transferFrom(address, address, uint256)
        public
        pure
        override(ERC20Upgradeable, IERC20)
        returns (bool)
    {
        revert SharesNotTransferable();
    }

    /// @notice totalAssets = internal ledgers + venue valuation. CDT buffer
    ///         valued 1:1 (peg-book, same convention as the Transmuter).
    function totalAssets() public view override returns (uint256) {
        return idleLedger + cdtBufferLedger + _venueTotalSafe();
    }

    /// @dev Inflation-attack hardening on top of the factory's permanent
    ///      dead-shares seed.
    function _decimalsOffset() internal pure override returns (uint8) {
        return 3;
    }

    function deposit(uint256 assets, address receiver)
        public
        override
        nonReentrant
        rateAssured
        returns (uint256 shares)
    {
        if (receiver != msg.sender) revert ReceiverMustBeSender();
        if (depositsPaused) revert DepositsArePaused();
        if (divested) revert VaultDivested();
        shares = super.deposit(assets, receiver);
        idleLedger += assets;
        depositPrincipal[receiver] += assets; // CS-1 cost basis
        _syncVenueCache();
        _deployExcess();
        emit DepositedForUser(receiver, assets, shares);
    }

    function mint(uint256 shares, address receiver)
        public
        override
        nonReentrant
        rateAssured
        returns (uint256 assets)
    {
        if (receiver != msg.sender) revert ReceiverMustBeSender();
        if (depositsPaused) revert DepositsArePaused();
        if (divested) revert VaultDivested();
        assets = super.mint(shares, receiver);
        idleLedger += assets;
        depositPrincipal[receiver] += assets; // CS-1 cost basis
        _syncVenueCache();
        _deployExcess();
        emit DepositedForUser(receiver, assets, shares);
    }

    function withdraw(uint256 assets, address receiver, address owner_)
        public
        override
        pokeCoverageAccrual(owner_)
        nonReentrant
        rateAssured
        returns (uint256 shares)
    {
        if (receiver != msg.sender || owner_ != msg.sender) revert ReceiverMustBeSender();
        // H11: bound the request to REAL liquidity (idle + CDT buffer + venue-
        // liquid) before burning. `_payout` is best-effort — without this a
        // request beyond available liquidity burns the full shares but delivers
        // only a partial amount, silently forfeiting the shortfall to the pool
        // (front-runnable: drain liquidity ahead of a victim's withdraw).
        uint256 maxA = maxWithdraw(owner_);
        if (assets > maxA) revert ERC4626ExceededMaxWithdraw(owner_, assets, maxA);
        shares = previewWithdraw(assets);
        _burn(owner_, shares);
        _reducePrincipal(owner_, assets); // CS-1: withdrawing consumes cost basis
        _payout(receiver, assets);
        _refillBuffer();
        emit WithdrawnForUser(owner_, assets, shares);
        emit Withdraw(msg.sender, receiver, owner_, assets, shares);
    }

    function redeem(uint256 shares, address receiver, address owner_)
        public
        override
        pokeCoverageAccrual(owner_)
        nonReentrant
        rateAssured
        returns (uint256 assets)
    {
        if (receiver != msg.sender || owner_ != msg.sender) revert ReceiverMustBeSender();
        // H11: bound to real redeemable liquidity before burning (see withdraw).
        uint256 maxS = maxRedeem(owner_);
        if (shares > maxS) revert ERC4626ExceededMaxRedeem(owner_, shares, maxS);
        assets = previewRedeem(shares);
        _burn(owner_, shares);
        _reducePrincipal(owner_, assets); // CS-1: redeeming consumes cost basis
        _payout(receiver, assets);
        _refillBuffer();
        emit WithdrawnForUser(owner_, assets, shares);
        emit Withdraw(msg.sender, receiver, owner_, assets, shares);
    }

    /// @notice Reflects REAL liquidity: idle + venue + (CDT-fallback slice).
    function maxWithdraw(address owner_) public view override returns (uint256) {
        uint256 claim = convertToAssets(balanceOf(owner_));
        uint256 liquid = idleLedger + cdtBufferLedger + _venueLiquidSafe();
        return claim < liquid ? claim : liquid;
    }

    function maxRedeem(address owner_) public view override returns (uint256) {
        uint256 bal = balanceOf(owner_);
        uint256 maxA = maxWithdraw(owner_);
        uint256 claim = convertToAssets(bal);
        if (claim <= maxA) return bal;
        return convertToShares(maxA);
    }

    function maxDeposit(address) public view override returns (uint256) {
        if (depositsPaused || divested) return 0;
        return _venueDepositCapacity();
    }

    function maxMint(address a) public view override returns (uint256) {
        uint256 maxA = maxDeposit(a);
        return maxA == type(uint256).max ? maxA : convertToShares(maxA);
    }

    // =================================================================
    // IDeployableVenue (§11.8.2 / §11.8.3)
    // =================================================================

    // `userDeposit(address)` retired to VaultLens (docs/LENS-MIGRATION-MAP.md,
    // wave 1): pure `balanceOf`+`convertToAssets` composition, no on-chain
    // consumer.

    /// @notice CDT deliverable for `user` right now through the FULL
    ///         conversion path. Returns 0 (the LE's legitimate-skip path,
    ///         never a ban) under read-only reentrancy.
    function retrievableCdt(address user) public view returns (uint256) {
        if (_reentrancyGuardEntered()) return 0;
        uint256 claim = convertToAssets(balanceOf(user));
        uint256 liquid = _liquidCdt();
        return claim < liquid ? claim : liquid;
    }

    /// @inheritdoc ICarryCoverage
    /// @dev CS-1 coverage surface (docs/CARRY-SPINE-DESIGN.md §2): the CDT-
    ///      value (peg-book 1:1 — the deposit-asset amount IS the CDT value
    ///      for paired-asset instances) of `user`'s DEPLOYED PRINCIPAL,
    ///      `min(convertToAssets(balanceOf(user)), depositPrincipal(user))`.
    ///      The principal cap means marked-up venue quotes can never mint
    ///      coverage. Returns 0 under read-only reentrancy exactly like
    ///      `retrievableCdt` — Cdp reads this at every accrual under a gas cap
    ///      and treats any failure/zero as the CHARGE side (no free-rating).
    ///      Deliberately does NOT walk the Transmuter (unlike `retrievableCdt`
    ///      liquidity): this must stay cheap.
    function coverageOf(address user) public view returns (uint256) {
        if (_reentrancyGuardEntered()) return 0;
        uint256 claim = convertToAssets(balanceOf(user));
        uint256 principal = depositPrincipal[user];
        return claim < principal ? claim : principal;
    }

    /// @dev CDT the vault could deliver right now, pool-wide.
    function _liquidCdt() internal view returns (uint256) {
        uint256 depositTokenLiquid = idleLedger + _venueLiquidSafe();
        if (_isCdtVault()) {
            return depositTokenLiquid + cdtBufferLedger;
        }
        // USDC vault: conversion capped by the Transmuter's LIVE bounds —
        // mirror transmute STEP 2b (LP floor) + STEP 4 (escrow-only,
        // post-P-19), then haircut by the max usage fee (conservative:
        // never over-promise the LE).
        uint256 lpDeposited = transmuter.cumulativePairedDeposited();
        uint256 lpSwapped = transmuter.cumulativePairedSwappedIn();
        uint256 lpFloorRoom = lpDeposited > lpSwapped ? lpDeposited - lpSwapped : 0;
        uint256 convertibleUsdc =
            depositTokenLiquid < lpFloorRoom ? depositTokenLiquid : lpFloorRoom;
        uint256 netCdt = convertibleUsdc
            - convertibleUsdc.mulDiv(
                MembraneConstants.MAX_USAGE_FEE, MembraneConstants.DECIMAL_FRACTIONAL
            );
        uint256 trCdtBal = cdt.balanceOf(address(transmuter));
        uint256 escrow = transmuter.seniorRefillEscrow();
        uint256 trInstant = trCdtBal > escrow ? trCdtBal - escrow : 0;
        if (netCdt > trInstant) netCdt = trInstant;
        return cdtBufferLedger + netCdt;
    }

    /// @notice LE-only recall (§11.8.3): best-effort, revert-free,
    ///         swap-free (Transmuter conversion only), balance-delta
    ///         measured everywhere. The LE measures its own delta.
    // REENTRANCY: guarded DESPITE onlyLiquidationEngine — this function
    // calls untrusted external code (venue) mid-body, and the LE invokes
    // it via gas-metered try/catch, so a guard revert degrades to a venue
    // ban, never a cascade deadlock (Phase N.0 carve-out inapplicable).
    function repayUserDebt(address user, uint256 amount)
        external
        onlyLiquidationEngine
        nonReentrant
        returns (uint256 sent)
    {
        uint256 claim = convertToAssets(balanceOf(user));
        uint256 target = amount < claim ? amount : claim;
        if (target == 0) return 0;

        // [STEP 1: serve from the pre-converted CDT buffer.]
        uint256 fromBuffer = target < cdtBufferLedger ? target : cdtBufferLedger;
        uint256 valueSpent = fromBuffer; // deposit-token-equivalent burned from the pool

        // [STEP 2: gather deposit token (idle first, then venue) and
        //          convert if this is a USDC vault.]
        uint256 stillNeeded = target - fromBuffer;
        uint256 cdtFromConversion = 0;
        if (stillNeeded > 0) {
            uint256 gathered = stillNeeded < idleLedger ? stillNeeded : idleLedger;
            if (gathered < stillNeeded && gasleft() > REPAY_RESERVE_GAS) {
                // Venue withdraw with reserve gas; failure recorded for the
                // emergency-divest probe and served from what we have.
                try this.extRecallVenueWithdraw{gas: gasleft() - REPAY_RESERVE_GAS}(
                    stillNeeded - gathered
                ) returns (uint256 got) {
                    gathered += got;
                } catch {
                    _noteProbeFailure();
                }
            }
            if (_isCdtVault()) {
                // `gathered` ≤ idleLedger by construction (the venue pull
                // credited idleLedger before adding to `gathered`).
                idleLedger -= gathered;
                cdtFromConversion = gathered;
                valueSpent += gathered;
            } else if (gathered > 0) {
                // Transmuter conversion (permissionless direction). The
                // retrievableCdt read in this same tx already reflected the
                // live bound, but clamp defensively via try/catch.
                idleLedger -= gathered;
                uint256 preCdt = cdt.balanceOf(address(this));
                IERC20(asset()).forceApprove(address(transmuter), gathered);
                try transmuter.transmute(false, gathered, address(this)) {
                    cdtFromConversion = cdt.balanceOf(address(this)) - preCdt;
                    valueSpent += gathered;
                } catch {
                    // Conversion refused: restore the ledger, serve buffer only.
                    IERC20(asset()).forceApprove(address(transmuter), 0);
                    idleLedger += gathered;
                }
            }
        }

        sent = fromBuffer + cdtFromConversion;
        if (sent == 0) return 0;

        // [STEP 3: burn the user's shares for the VALUE consumed (buffer at
        //          1:1 + deposit token spent — the conversion fee is the
        //          liquidated user's cost), rounding UP, capped at balance.]
        cdtBufferLedger -= fromBuffer;
        uint256 supply = totalSupply();
        uint256 ta = totalAssets() + valueSpent; // pre-deduction basis
        uint256 burn = valueSpent.mulDiv(supply, ta, Math.Rounding.Ceil);
        uint256 bal = balanceOf(user);
        if (burn > bal) burn = bal;
        _burn(user, burn);
        // CS-1: an LE recall DOES consume the user's principal (unlike an
        // intent fulfillment, which is yield-only). Reduce the cost basis by
        // the PRE-FEE value that left the user's position (`valueSpent` =
        // buffer served 1:1 + deposit token gathered), NOT the post-fee CDT
        // delivered (`sent`). For USDC vaults the Transmuter usage fee makes
        // `sent < valueSpent`, so reducing by `sent` would leave principal
        // inflated by the fee and `coverageOf`'s min() would pass that
        // inflation through in the solvent case (claim >= principal) — free
        // coverage, violating CS-1's charge-side principle. `valueSpent` is
        // the exact basis the shares were burned at above, so the cost basis
        // and the share ledger stay consistent. CDT vaults take no fee
        // (`sent == valueSpent`), so this path is behaviour-identical there.
        _reducePrincipal(user, valueSpent);

        // [STEP 4: deliver CDT to the LE (msg.sender), which balance-delta
        //          measures on its side. CDT is protocol-minted, hook-free.]
        cdt.safeTransfer(msg.sender, sent);
        emit RecallServed(user, amount, sent);
        _checkInvariants();
    }

    /// @dev External self-call shim so the venue withdraw can be gas-capped
    ///      inside `repayUserDebt`. Credits idle with the balance-delta.
    function extRecallVenueWithdraw(uint256 amount) external returns (uint256 got) {
        if (msg.sender != address(this)) revert OnlySelf();
        got = _venueWithdraw(amount);
        idleLedger += got;
    }

    // =================================================================
    // Buffer + deployment (§11.8.4)
    // =================================================================

    function _bufferTarget() internal view returns (uint256) {
        return totalAssets().mulDiv(bufferBps, 10_000);
    }

    /// @dev Deploy idle above the buffer target into the venue.
    function _deployExcess() internal {
        if (divested) return;
        uint256 target = _bufferTarget();
        uint256 buffered = idleLedger + cdtBufferLedger;
        if (buffered <= target) return;
        uint256 excess = buffered - target;
        if (excess > idleLedger) excess = idleLedger; // never deploy the CDT slice
        if (excess == 0) return;
        uint256 capacity = _venueDepositCapacity();
        if (excess > capacity) excess = capacity;
        if (excess == 0) return;
        // Balance-delta on our own asset balance: a partial/no-op venue
        // accept (cap race) must not desync the ledger.
        uint256 pre = IERC20(asset()).balanceOf(address(this));
        IERC20(asset()).forceApprove(_venueSpender(), excess);
        _venueDeposit(excess);
        uint256 deployed = pre - IERC20(asset()).balanceOf(address(this));
        idleLedger -= deployed;
        IERC20(asset()).forceApprove(_venueSpender(), 0);
        _syncVenueCache();
    }

    /// @dev Refill the buffer from the venue after a withdrawal (§11.8.4).
    function _refillBuffer() internal {
        uint256 target = _bufferTarget();
        uint256 buffered = idleLedger + cdtBufferLedger;
        if (buffered >= target) return;
        uint256 shortfall = target - buffered;
        uint256 liquid = _venueLiquidSafe();
        uint256 pull = shortfall > liquid ? liquid : shortfall;
        if (pull > 0) {
            // Non-reverting: a bricked venue must not block user withdrawals.
            try this.extRecallVenueWithdraw{gas: gasleft() > REPAY_RESERVE_GAS ? gasleft() - REPAY_RESERVE_GAS : 0}(
                pull
            ) {} catch {
                _noteProbeFailure();
            }
            _syncVenueCache();
        }
        // AUTOSTART (owner ruling): any shortfall the LIQUID venue could not
        // satisfy hands off to the variant's delayed-exit path (e.g. sUSDe
        // cooldown). Best-effort — the hook MUST NOT revert this withdrawal.
        if (pull < shortfall) {
            _onBufferShortfall(shortfall - pull);
        }
    }

    /// @notice Permissionless crank: top up the pre-converted CDT slice of
    ///         the buffer (USDC vaults) and re-deploy excess idle.
    function rebalanceBuffer() external nonReentrant {
        if (!_isCdtVault()) {
            uint256 cdtTarget = _bufferTarget().mulDiv(bufferCdtBps, 10_000);
            if (cdtBufferLedger < cdtTarget) {
                uint256 need = cdtTarget - cdtBufferLedger;
                if (need > idleLedger) need = idleLedger;
                if (need > 0) {
                    idleLedger -= need;
                    uint256 preCdt = cdt.balanceOf(address(this));
                    IERC20(asset()).forceApprove(address(transmuter), need);
                    try transmuter.transmute(false, need, address(this)) {
                        // Fee is socialized (tiny, bounded by MAX_USAGE_FEE):
                        // the CDT slice exists to guarantee recall liveness.
                        cdtBufferLedger += cdt.balanceOf(address(this)) - preCdt;
                    } catch {
                        IERC20(asset()).forceApprove(address(transmuter), 0);
                        idleLedger += need;
                    }
                }
            }
        }
        _deployExcess();
        _checkInvariants();
    }

    /// @dev Payout deposit token; falls back to the CDT slice at 1:1 when
    ///      the deposit token is short (mirrors the Transmuter's
    ///      denomination-fallback exit convention).
    function _payout(address to, uint256 assets) internal {
        uint256 fromIdle = assets < idleLedger ? assets : idleLedger;
        uint256 remaining = assets - fromIdle;
        idleLedger -= fromIdle;

        if (remaining > 0) {
            uint256 got = _venueWithdraw(remaining);
            _syncVenueCache();
            if (got > remaining) {
                idleLedger += got - remaining;
                got = remaining;
            }
            remaining -= got;
            fromIdle += got;
        }
        if (fromIdle > 0) IERC20(asset()).safeTransfer(to, fromIdle);
        if (remaining > 0) {
            // CDT fallback (1:1 book value; only reachable when venue
            // liquidity ran short of maxWithdraw's promise mid-tx).
            uint256 fromCdt = remaining < cdtBufferLedger ? remaining : cdtBufferLedger;
            cdtBufferLedger -= fromCdt;
            if (fromCdt > 0) cdt.safeTransfer(to, fromCdt);
        }
    }

    // =================================================================
    // Divest (§11.8.5)
    // =================================================================

    function divest() external onlyOwner nonReentrant {
        _divest(false);
    }

    function emergencyDivest() external nonReentrant {
        if (probeFailedSince == 0 || block.timestamp - probeFailedSince < DIVEST_TRIGGER_WINDOW)
        {
            revert DivestTriggerNotMet();
        }
        _divest(true);
    }

    function reinvest() external onlyOwner nonReentrant {
        if (!divested) revert NotDivested();
        divested = false;
        _deployExcess();
        emit Reinvested(msg.sender);
        _checkInvariants();
    }

    function _divest(bool emergency) internal {
        divested = true;
        uint256 liquid = _venueLiquidSafe();
        uint256 recovered = 0;
        if (liquid > 0) {
            recovered = _venueWithdraw(liquid);
            idleLedger += recovered;
        }
        _syncVenueCache();
        emit Divested(msg.sender, emergency, recovered);
        _checkInvariants();
    }

    function _noteProbeFailure() internal {
        if (probeFailedSince == 0) {
            probeFailedSince = uint64(block.timestamp);
            emit VenueProbeFailed(probeFailedSince);
        }
    }

    /// @notice Permissionless health-probe crank: starts/clears the
    ///         emergency-divest clock based on observable venue state.
    function pokeVenueProbe() external nonReentrant {
        bool failing = _venueLiquidSafe() == 0 && _venueTotalSafe() > 0;
        if (failing) {
            _noteProbeFailure();
        } else if (probeFailedSince != 0) {
            probeFailedSince = 0;
            emit VenueProbeRecovered();
        }
    }

    // =================================================================
    // Owner config
    // =================================================================

    function setDepositsPaused(bool paused) external onlyOwner {
        depositsPaused = paused;
        emit DepositsPaused(paused);
    }

    function setBufferBps(uint16 bufferBps_, uint16 bufferCdtBps_) external onlyOwner {
        if (bufferBps_ < BUFFER_MIN_BPS || bufferBps_ > BUFFER_MAX_BPS) {
            revert BufferOutOfBounds(bufferBps_);
        }
        if (bufferCdtBps_ > 10_000) revert BufferOutOfBounds(bufferCdtBps_);
        bufferBps = bufferBps_;
        bufferCdtBps = bufferCdtBps_;
        emit BufferUpdated(bufferBps_, bufferCdtBps_);
    }

    // =================================================================
    // Yield history (§11.8.7)
    // =================================================================

    function crankRealizedAPR() external nonReentrant {
        uint256 sinceLast = block.timestamp - lastCheckpointAt;
        if (checkpointCount > 0 && sinceLast < MIN_CHECKPOINT_INTERVAL) {
            revert CheckpointTooSoon(sinceLast);
        }
        uint192 rate = uint192(_rate());
        if (checkpointCount > 0) {
            Checkpoint storage last =
                _checkpoints[(checkpointHead + MAX_CHECKPOINTS - 1) % MAX_CHECKPOINTS];
            if (last.rate == rate) {
                // Merge-same-rate (Rust crank_realized_apr parity): extend
                // the run instead of burning a slot.
                last.timestamp = uint64(block.timestamp);
                lastCheckpointAt = uint64(block.timestamp);
                return;
            }
        }
        _checkpoints[checkpointHead] = Checkpoint(rate, uint64(block.timestamp));
        checkpointHead = (checkpointHead + 1) % MAX_CHECKPOINTS;
        if (checkpointCount < MAX_CHECKPOINTS) checkpointCount++;
        lastCheckpointAt = uint64(block.timestamp);
        emit CheckpointAppended(rate, uint64(block.timestamp));
    }

    // `realizedApr(uint256)` retired to VaultLens (docs/LENS-MIGRATION-MAP.md,
    // wave 1): the lens re-derives it from `checkpointHead`/`checkpointCount`/
    // `checkpointAt` + `convertToAssets(1e18)` — `checkpointAt` below is the
    // minimal ring-buffer accessor it (and any other reader) needs.

    function checkpointAt(uint256 i) external view returns (uint192 rate, uint64 timestamp) {
        Checkpoint memory c = _checkpoints[i % MAX_CHECKPOINTS];
        return (c.rate, c.timestamp);
    }

    // =================================================================
    // Yield intents (§11.8.6)
    // =================================================================

    /// @inheritdoc IDeploymentVault
    function setIntent(
        IntentMode mode,
        address recipient,
        uint256 positionId,
        bytes32 borrowAsset,
        uint16 keeperFeeBps,
        uint96 minYieldValue
    ) external nonReentrant {
        if (keeperFeeBps > MAX_KEEPER_FEE_BPS) revert KeeperFeeTooHigh(keeperFeeBps);
        if (mode == IntentMode.Distribute && recipient == address(0)) revert ZeroAddress();
        YieldIntent storage it = intents[msg.sender];
        it.mode = mode;
        it.recipient = recipient;
        it.positionId = positionId;
        it.borrowAsset = borrowAsset;
        it.keeperFeeBps = keeperFeeBps;
        it.minYieldValue = minYieldValue;
        // Checkpoint to the CURRENT rate on every (re)set: yield accrued
        // before the intent existed is never keeper-extractable.
        it.lastConversionRate = _rate();
        emit IntentSet(msg.sender, mode, recipient, positionId);
    }

    /// @inheritdoc IDeploymentVault
    function fulfillIntents(address[] calldata users) external nonReentrant {
        if (users.length > MAX_INTENT_BATCH) revert BatchTooLarge(users.length);
        for (uint256 i = 0; i < users.length; i++) {
            // Per-user try-continue: one failing user (frozen CDP, refused
            // conversion, illiquid venue) must not brick the batch.
            try this.extFulfillIntent(users[i], msg.sender) {} catch {}
        }
        _checkInvariants();
    }

    /// @dev Self-call shim for per-user try-continue. Not public API.
    function extFulfillIntent(address user, address keeper) external {
        if (msg.sender != address(this)) revert OnlySelf();
        YieldIntent storage it = intents[user];
        if (it.mode != IntentMode.RepayCdp && it.mode != IntentMode.Distribute) return;

        // [STEP 1: realized yield above the user's rate checkpoint.
        //          PRINCIPAL IS NEVER KEEPER-TOUCHABLE — the checkpoint is
        //          the liquidation-ordering answer too: a front-run
        //          fulfillment moves at most yield the user already owned.]
        // CS-1: because this payout is yield-only (bounded by shares × (rate −
        // checkpoint), never dipping below the checkpoint), it NEVER dips into
        // principal — so `depositPrincipal` is deliberately NOT reduced here.
        // The share burn below lowers `convertToAssets(balanceOf)` toward, but
        // not below, the retained principal, so `coverageOf`'s min-cap is
        // unaffected. (If the burn ever exceeded yield, that would be a STEP-1
        // invariant break, not a principal-ledger concern.)
        uint256 rate = _rate();
        uint256 last = it.lastConversionRate;
        if (rate <= last) return;
        uint256 shares = balanceOf(user);
        uint256 yieldValue = shares.mulDiv(rate - last, 1e18);
        if (yieldValue == 0 || yieldValue < it.minYieldValue) return;

        // [STEP 2: gather deposit token (idle, then venue best-effort);
        //          clamp to what is actually liquid.]
        uint256 avail = idleLedger;
        if (avail < yieldValue) {
            uint256 got = _venueWithdraw(yieldValue - avail);
            idleLedger += got;
            _syncVenueCache();
            avail = idleLedger;
        }
        if (yieldValue > avail) yieldValue = avail;
        if (yieldValue == 0 || yieldValue < it.minYieldValue) return;

        // [STEP 3: burn the user's shares for the realized value (ceil,
        //          capped) BEFORE any payout — CEI.]
        uint256 burn = yieldValue.mulDiv(totalSupply(), totalAssets(), Math.Rounding.Ceil);
        if (burn > shares) burn = shares;
        _burn(user, burn);
        idleLedger -= yieldValue;

        // [STEP 4: keeper fee, then route by mode.]
        uint256 keeperFee = yieldValue.mulDiv(it.keeperFeeBps, 10_000);
        uint256 net = yieldValue - keeperFee;
        if (keeperFee > 0) IERC20(asset()).safeTransfer(keeper, keeperFee);

        if (it.mode == IntentMode.Distribute) {
            IERC20(asset()).safeTransfer(it.recipient, net);
        } else {
            // RepayCdp: convert to CDT if needed, then repay; any failure
            // or refund falls through to the user directly in CDT (or the
            // deposit token if conversion was refused).
            uint256 cdtAmt;
            if (_isCdtVault()) {
                cdtAmt = net;
            } else {
                uint256 preCdt = cdt.balanceOf(address(this));
                IERC20(asset()).forceApprove(address(transmuter), net);
                try transmuter.transmute(false, net, address(this)) {
                    cdtAmt = cdt.balanceOf(address(this)) - preCdt;
                } catch {
                    IERC20(asset()).forceApprove(address(transmuter), 0);
                    IERC20(asset()).safeTransfer(user, net); // conversion refused
                }
            }
            if (cdtAmt > 0) {
                uint256 preCdt2 = cdt.balanceOf(address(this));
                cdt.forceApprove(cdpContract, cdtAmt);
                try ICdpRepayMin(cdpContract).repay(
                    it.positionId, user, cdtAmt, it.borrowAsset
                ) {
                    // Excess above the position's debt is refunded to us —
                    // forward it to the user.
                    uint256 leftover = cdt.balanceOf(address(this)) - (preCdt2 - cdtAmt);
                    if (leftover > 0) cdt.safeTransfer(user, leftover);
                } catch {
                    cdt.forceApprove(cdpContract, 0);
                    cdt.safeTransfer(user, cdtAmt); // frozen CDP etc.
                }
            }
        }

        // [STEP 5: re-checkpoint at the post-op rate.]
        it.lastConversionRate = _rate();
        emit IntentFulfilled(user, it.mode, yieldValue, keeperFee);
    }

    /// @inheritdoc IDeploymentVault
    function compoundRewards() external nonReentrant {
        (address[] memory tokens, uint256[] memory amounts) = _claimRewards();
        uint256 credited = 0;
        for (uint256 i = 0; i < tokens.length; i++) {
            if (amounts[i] == 0) continue;
            if (tokens[i] == asset()) {
                idleLedger += amounts[i];
                credited += amounts[i];
                continue;
            }
            // Q26-V1: floor the sale at oracle value less
            // REWARD_SALE_TOLERANCE_BPS. The router's own floor allows 90%
            // slippage (sized for the liquidation sell wall), so minCdtOut = 0
            // let any caller sandwich this permissionless crank down to ~10%
            // of oracle value. Unsafe oracle / unconfigured token ⇒ the quote
            // reverts ⇒ skip; the reward stays held and retries on a later
            // crank. The ONLY DEX swap in the system.
            ISellWallQuote r = ISellWallQuote(address(sellWallRouter));
            uint256 minOut;
            try r.expectedCdtFor(tokens[i], amounts[i]) returns (uint256 e) {
                minOut = e.mulDiv(10_000 - REWARD_SALE_TOLERANCE_BPS, 10_000);
            } catch {
                continue;
            }
            if (minOut == 0) continue;
            // Pull-based sale: the router takes exactly `amounts[i]` from us,
            // so a refused swap reverts atomically and nothing is stranded at
            // the router.
            IERC20(tokens[i]).forceApprove(address(r), amounts[i]);
            try r.sellToCdtFrom(tokens[i], amounts[i], minOut) returns (uint256 cdtOut) {
                if (_isCdtVault()) {
                    idleLedger += cdtOut;
                } else {
                    cdtBufferLedger += cdtOut; // CDT credits the buffer slice
                }
                credited += cdtOut;
            } catch {
                IERC20(tokens[i]).forceApprove(address(r), 0);
            }
        }
        if (credited > 0) _deployExcess();
        emit RewardsCompounded(msg.sender, credited);
        _checkInvariants();
    }

    // =================================================================
    // Internal helpers + invariants
    // =================================================================

    function _isCdtVault() internal view returns (bool) {
        return asset() == address(cdt);
    }

    /// @dev CS-1: subtract `amount` from `user`'s cost basis, floored at zero
    ///      (subtract `min(amount, principal)`). Called on every principal-
    ///      consuming exit (withdraw/redeem/LE recall) so coverage tracks the
    ///      capital actually still deployed.
    /// @dev R4 (owner ruling 2026-09-06, carry-spine risk review): best-effort
    ///      `Cdp.accrue` poke ahead of a withdraw/redeem.
    ///
    ///      `Cdp.accrue` is permissionless (Cdp.sol:2359) but nothing routes a
    ///      venue withdraw through `CdpRouter`, so an EOA could not atomically
    ///      settle its covered window before shrinking coverage. Cdp's STEP-1b
    ///      clamp charges the window at `min(coverage now, coverage at last
    ///      accrual)` (Cdp.sol:4138-4150), so a withdraw that lands first
    ///      retro-charges the WHOLE elapsed window at the post-withdraw
    ///      coverage — up to a full window of avoidance-rate interest on
    ///      coverage the borrower actually had. Poking here settles the window
    ///      at the pre-withdraw coverage, automatically and for free.
    ///
    ///      BEST-EFFORT ONLY. Every failure mode degrades to exactly today's
    ///      behavior (the charge side), never to a blocked withdrawal:
    ///        - `cdpContract` unset or code-less (unit fixtures stub it with an
    ///          EOA): skipped up front. Required — Solidity's extcodesize
    ///          precheck on a value-returning call to a code-less address
    ///          reverts in THIS contract, where `try/catch` cannot catch it.
    ///        - not stamped for this vault (`positionId == 0`): skipped, so a
    ///          non-participant pays no extra gas.
    ///        - stamp read reverts / accrue reverts / accrue OOGs: swallowed.
    function _pokeCoverageAccrual(address owner_) internal {
        address cdpAddr = cdpContract;
        if (cdpAddr == address(0) || cdpAddr.code.length == 0) return;
        uint256 positionId;
        try ICdpAccruePoke(cdpAddr).venueCoverageClaimedBy{gas: EXT_VIEW_GAS}(
            owner_, address(this)
        ) returns (uint256 id) {
            positionId = id;
        } catch {
            return;
        }
        if (positionId == 0) return;
        uint256[] memory ids = new uint256[](1);
        ids[0] = positionId;
        try ICdpAccruePoke(cdpAddr).accrue{gas: ACCRUE_POKE_GAS}(owner_, ids) {} catch {}
    }

    function _reducePrincipal(address user, uint256 amount) internal {
        uint256 principal = depositPrincipal[user];
        depositPrincipal[user] = amount < principal ? principal - amount : 0;
    }

    /// @dev Spender for `_venueDeposit` approvals (variant venue address).
    function _venueSpender() internal view virtual returns (address);

    function _rate() internal view returns (uint256) {
        return convertToAssets(1e18);
    }

    function _syncVenueCache() internal {
        try this.extVenueTotal{gas: EXT_VIEW_GAS}() returns (uint256 v) {
            lastVenueTotal = v;
        } catch {
            // keep the stale cache — conservative-degrade
        }
    }

    /// @dev Phase N.1 terminal invariants (cheap predicates only).
    function _checkInvariants() internal view {
        if (_isCdtVault()) {
            if (idleLedger + cdtBufferLedger > cdt.balanceOf(address(this))) {
                revert InvariantViolation_LedgerExceedsBalance();
            }
        } else {
            if (idleLedger > IERC20(asset()).balanceOf(address(this))) {
                revert InvariantViolation_LedgerExceedsBalance();
            }
            if (cdtBufferLedger > cdt.balanceOf(address(this))) {
                revert InvariantViolation_LedgerExceedsBalance();
            }
        }
        if (bufferBps < BUFFER_MIN_BPS || bufferBps > BUFFER_MAX_BPS) {
            revert InvariantViolation_BufferBounds();
        }
        if (checkpointCount > 1) {
            Checkpoint memory newest =
                _checkpoints[(checkpointHead + MAX_CHECKPOINTS - 1) % MAX_CHECKPOINTS];
            Checkpoint memory prev =
                _checkpoints[(checkpointHead + MAX_CHECKPOINTS - 2) % MAX_CHECKPOINTS];
            if (newest.timestamp < prev.timestamp) {
                revert InvariantViolation_CheckpointOrder();
            }
        }
    }

    /// @dev Reserved storage gap.
    uint256[38] private __gap;
}
