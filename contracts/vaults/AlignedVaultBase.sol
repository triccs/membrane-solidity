// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ERC4626} from "@openzeppelin/contracts/token/ERC20/extensions/ERC4626.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuardTransient} from
    "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {ICuratorRegistry} from "../interfaces/ICuratorRegistry.sol";
import {IPointsAwardable, PointsSystem} from "../PointsSystem.sol";

/// @title  AlignedVaultBase
/// @notice The family-generic curator-alignment machinery (S4 of the
///         wrapped-family consolidation, doc §6). Extracted verbatim from the
///         historical first aligned template (`VenueVault`, S3 at 5b24a291) so the DiscoVault (S5) and
///         TrancheVault (S6) templates inherit a PROVEN base instead of
///         re-implementing L1-3+G. PORT-ONLY — no Rust analogue.
///
///         What lives here (the alignment stack, doc §2/§4 P1):
///         - the owner/curator role state + `setCurator`/`transferOwnership`;
///         - the curator fee (`curatorFeeWad`) declare flow (HP-5 gated increase)
///           and the curator-affiliate leg (owner ruling 2026-08-20);
///         - the L1 honest TIME-WEIGHTED skin accumulator (checkpointed in the
///           `_update` hook, aged at settle) → `_curatorSkinRatioWad`;
///         - the L3 realized-loss bridge (`_handleRealizedLoss`): buffer-first
///           absorption → `reportCuratorLoss` (points forfeiture) →
///           `slashOnLoss` (pro-rata bond slash), all best-effort;
///         - the G fee-first-loss buffer (FIFO epoch buckets, first-loss draw,
///           `withdrawBufferedFees` after `VESTING_EPOCHS`);
///         - the settle-time award (`_settleCuratorLeg`): honest skin+gain
///           passed to the 4-arg `awardCuratorFee`, sacrifice toggle applied.
///
///         What each template supplies (the venue/strategy seam) via virtual
///         hooks:
///         - `_managedTVL()`   — the skin/gain-ratio denominator;
///         - `_creditBacking`  — move value INTO user backing (first-loss draw);
///         - `_debitBacking`   — remove realized value from backing (curator pay);
///         - `_checkBacking`   — the state-vs-balance tripwire.
///         The realized GAIN itself is measured and handed in by the template's
///         own settle path (the venue realizes the gain, then calls
///         `_settleCuratorLeg`); the base owns everything downstream of that.
///
///         Non-transferable shares (house rule) and the virtual-shares inflation
///         defense (decimals offset) are enforced here for the whole family.
abstract contract AlignedVaultBase is ERC4626, ReentrancyGuardTransient {
    using SafeERC20 for IERC20;
    using Math for uint256;

    // =================================================================
    // Constants (port-immutable, family-generic)
    // =================================================================

    /// @dev Virtual-shares offset (10^OFFSET virtual shares/assets). Factory-
    ///      friendly inflation defense — no per-instance dead-deposit seed.
    uint8 internal constant DECIMALS_OFFSET = 6;

    uint256 internal constant WAD = 1e18;

    /// @dev Fee-buffer epoch length. Mirrors `PointsSystem.EPOCH_DURATION_S`
    ///      so the buffer's vesting deferral aligns with the L2 points window.
    uint256 internal constant EPOCH_DURATION_S = 30 days;

    /// @dev Vesting horizon in epochs (G buffer + skin window). Mirrors
    ///      `PointsSystem.OWNER_TBD_VESTING_EPOCHS`: buffered curator fees
    ///      release VESTING_EPOCHS after the epoch earned, and skin bought
    ///      inside this window is time-weighted toward ~nothing.
    uint256 internal constant VESTING_EPOCHS = 3;

    /// @dev Skin time-weighting window (VESTING_EPOCHS × EPOCH_DURATION_S =
    ///      90d). Own-share balance is averaged over this trailing window so
    ///      wash-skin deposited just before settle counts for ~nothing (L1,
    ///      doc §2 "TIME-WEIGHTED … defeats deposit-before-snapshot wash skin").
    uint256 internal constant SKIN_WINDOW_S = VESTING_EPOCHS * EPOCH_DURATION_S;

    /// @notice Gate on curator-fee increases. Mirrors the registry's
    ///         `DECLARE_GATE_S` on the protocol-rate declaration.
    uint256 public constant CURATOR_FEE_GATE_S = 7 days;

    // =================================================================
    // Immutable wiring (family-generic)
    // =================================================================

    /// @notice Economic registry (bond/cap/rank/slash/points). Immutable.
    ICuratorRegistry public immutable registry;

    /// @notice Fee-buffer epoch clock origin (deploy time). Buffered curator
    ///         fees are keyed by `currentFeeEpoch()` measured from here.
    uint64 public immutable feeEpochZero;

    // =================================================================
    // Roles (owner / curator) — the rest of the role square is template-local
    // =================================================================

    address public owner;
    address public curator;

    // =================================================================
    // Shared pending-value shape (curator fee here; template caps reuse it)
    // =================================================================

    struct PendingUint192 {
        uint192 value;
        uint64 validAt; // 0 ⇒ no pending change
    }

    // =================================================================
    // Profit tracker (HP-30/34) + curator fee split
    // =================================================================

    /// @notice HP-30/34 snapshot: managed TVL at the last settlement (or the
    ///         principal-adjusted baseline). Gains are measured against it.
    uint256 public lastSettledAssets;

    /// @notice HP-2 three-way split, curator leg: the curator's declared share
    ///         of realized gain (WAD), paid at settlement in the vault's deposit
    ///         asset. Market-discovered per HP-36/§A4. NEVER counted toward the
    ///         redemption ranking — only the PROTOCOL cut may (HP-35b).
    uint256 public curatorFeeWad;

    /// @notice Pending curator-fee INCREASE (HP-5 Flex precedent: rate
    ///         declarations are gated so depositors can exit first).
    ///         Decreases apply immediately.
    PendingUint192 public pendingCuratorFee;

    /// @notice Curator's affiliate (owner ruling 2026-08-20). Takes
    ///         `curatorAffiliateShareWad` OF THE CURATOR'S OWN fee leg at
    ///         settlement — never out of the protocol or user cuts.
    address public curatorAffiliate;

    /// @notice Share of the curator fee routed to the affiliate (WAD).
    uint256 public curatorAffiliateShareWad;

    // =================================================================
    // L1 skin accumulator (time-weighted own-share tracking)
    // =================================================================

    /// @notice Time-weighted curator share balance (share units), a sliding
    ///         `SKIN_WINDOW_S`-window average maintained O(1). Checkpointed on
    ///         every mint/burn touching the curator address and aged at settle.
    uint256 public curatorSkinTwShares;
    /// @notice Timestamp of the last skin checkpoint (0 ⇒ uninitialized).
    uint64 public curatorSkinLastTs;

    // =================================================================
    // Fee-first-loss buffer (G, Gearbox pattern, doc §2 "G")
    // =================================================================

    /// @notice Total buffered curator fees (deposit-asset units). Physically
    ///         held IN the vault but EXCLUDED from `totalAssets` until a loss
    ///         draws it into backing (first-loss) or it vests to the curator.
    uint256 public feeBufferLedger;
    /// @notice Per-epoch buffered curator fee (FIFO buckets keyed by the epoch
    ///         earned). Drained oldest-first on loss absorption and withdrawal.
    mapping(uint256 epoch => uint256 amount) public feeBufferByEpoch;
    /// @dev FIFO cursor: the oldest epoch that may still hold a live bucket.
    uint256 internal feeBufferHeadEpoch;

    /// @notice Loss low-water mark (deposit-asset units; 0 ⇒ no unrecovered
    ///         recognized loss). Tracks how far below the HWM has ALREADY been
    ///         reported/slashed so repeated permissionless settles while
    ///         underwater cannot re-report the same loss. Cleared on the next
    ///         gain settle; principal moves shift it in lockstep (`_baseline*`).
    uint256 public lossFloorAssets;

    // =================================================================
    // Events (family-generic)
    // =================================================================

    event OwnerSet(address indexed owner);
    event CuratorSet(address indexed curator);
    event CuratorFeeDeclared(uint256 feeWad, uint64 validAt);
    event CuratorFeeSet(uint256 feeWad);
    event CuratorFeeSettled(address indexed curator, uint256 amount);
    event CuratorAffiliateSet(address indexed affiliate, uint256 shareWad);
    event CuratorAffiliateFeeSettled(address indexed affiliate, uint256 amount);
    event CuratorFeeBuffered(uint256 indexed epoch, uint256 amount, uint256 bufferTotal);
    event BufferedFeesWithdrawn(address indexed curator, uint256 amount, uint256 throughEpoch);
    event RealizedLoss(uint256 newLoss, uint256 lossRatioWad, uint256 absorbedFromBuffer);

    // =================================================================
    // Errors (family-generic)
    // =================================================================

    error ZeroAddress();
    error MissingContractCode(address target);

    // The role-auth errors (NotOwner/NotCurator), the non-transferability error
    // (SharesNotTransferable), and the fee-cap error (CuratorFeeTooHigh) are
    // declared by the CONCRETE template and raised through the virtual seams
    // below (`onlyOwner`/`onlyCurator` modifiers, `_guardTransfer`,
    // `_requireFeeWithinCap`). Solidity resolves a custom error by name+params,
    // so the template owning the declaration lets tools reference
    // `Template.ErrorName.selector` while the base still drives the revert.

    // =================================================================
    // Modifiers (family-generic; bodies supplied by the template)
    // =================================================================

    modifier onlyOwner() virtual;
    modifier onlyCurator() virtual;

    // =================================================================
    // Constructor (generic wiring only; the template sets its own immutables)
    // =================================================================

    constructor(
        address owner_,
        IERC20 asset_,
        string memory name_,
        string memory symbol_,
        address registry_
    ) ERC20(name_, symbol_) ERC4626(asset_) {
        if (owner_ == address(0) || address(asset_) == address(0) || registry_ == address(0)) {
            revert ZeroAddress();
        }
        owner = owner_;
        registry = ICuratorRegistry(registry_);
        feeEpochZero = uint64(block.timestamp);
        emit OwnerSet(owner_);
    }

    // =================================================================
    // ERC-4626 identity: virtual-shares defense, non-transferable shares
    // =================================================================

    function _decimalsOffset() internal pure virtual override returns (uint8) {
        return DECIMALS_OFFSET;
    }

    /// @dev Mint/burn only — shares are non-transferable (house rule, enforced
    ///      by `_guardTransfer`). When the mint/burn touches the curator
    ///      address, checkpoint the skin accumulator FIRST (with the OLD balance
    ///      held over the interval). The `approve`/`transferFrom` entrypoints
    ///      are blocked by the template (they revert the template's own
    ///      non-transferability error).
    function _update(address from, address to, uint256 value) internal virtual override {
        _guardTransfer(from, to);
        address c = curator;
        if (c != address(0) && (from == c || to == c)) {
            _ageCuratorSkin(balanceOf(c));
        }
        super._update(from, to, value);
    }

    // =================================================================
    // Role administration (owner / curator)
    // =================================================================

    function setCurator(address newCurator) external onlyOwner {
        // Reset the time-weighted skin accumulator to the new curator's live
        // balance: the old curator's accrued own-share time no longer applies.
        curator = newCurator;
        curatorSkinTwShares = newCurator == address(0) ? 0 : balanceOf(newCurator);
        curatorSkinLastTs = uint64(block.timestamp);
        emit CuratorSet(newCurator);
    }

    function transferOwnership(address newOwner) external onlyOwner {
        if (newOwner == address(0)) revert ZeroAddress();
        owner = newOwner;
        emit OwnerSet(newOwner);
    }

    // =================================================================
    // Curator fee declaration (HP-5 gated increase, immediate decrease)
    // =================================================================

    /// @notice Declare the curator fee (WAD share of realized gain). Decreases
    ///         apply immediately; increases mature after `CURATOR_FEE_GATE_S`.
    function declareCuratorFee(uint256 feeWad) external onlyCurator {
        _requireFeeWithinCap(feeWad);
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
    ///         curator fee. Immediate — it redistributes only the curator's own
    ///         leg. Zero address or zero share disables the affiliate leg.
    function setCuratorAffiliate(address affiliate, uint256 shareWad) external onlyCurator {
        _requireFeeWithinCap(shareWad);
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

    // =================================================================
    // Fee-first-loss buffer (G) — epoch clock, vesting withdrawal
    // =================================================================

    /// @notice The current fee-buffer epoch (deploy-relative, 30-day epochs).
    function currentFeeEpoch() public view returns (uint256) {
        return (block.timestamp - uint256(feeEpochZero)) / EPOCH_DURATION_S;
    }

    /// @notice Withdraw all VESTED buffered curator fees up through
    ///         `throughEpoch` (clamped to the highest vested epoch), FIFO. A
    ///         bucket for epoch E vests once `currentFeeEpoch >= E +
    ///         VESTING_EPOCHS`. Buckets already drawn down by a loss absorption
    ///         pay only their residual. Curator/owner only.
    function withdrawBufferedFees(uint256 throughEpoch)
        external
        onlyCurator
        nonReentrant
        returns (uint256 paid)
    {
        uint256 cur = currentFeeEpoch();
        if (cur < VESTING_EPOCHS) return 0; // nothing vested yet
        uint256 vestedThrough = cur - VESTING_EPOCHS;
        if (throughEpoch > vestedThrough) throughEpoch = vestedThrough;

        for (uint256 e = feeBufferHeadEpoch; e <= throughEpoch; e++) {
            uint256 bucket = feeBufferByEpoch[e];
            if (bucket > 0) {
                feeBufferByEpoch[e] = 0;
                paid += bucket;
            }
        }
        if (feeBufferHeadEpoch <= throughEpoch) feeBufferHeadEpoch = throughEpoch + 1;

        if (paid > 0) {
            feeBufferLedger -= paid;
            IERC20(asset()).safeTransfer(curator, paid);
            emit BufferedFeesWithdrawn(curator, paid, throughEpoch);
        }
        _checkBacking();
    }

    // =================================================================
    // Settle-time curator leg (L1 award, affiliate, sacrifice, G buffer)
    // =================================================================

    /// @dev The realized curator-fee leg (HP-2), extracted from the template's
    ///      settle path. `curatorActual` is the deposit-asset amount actually
    ///      available for the curator leg (protocol leg already served, PROTOCOL
    ///      FIRST). `ta` is the managed TVL snapshot, `gain` the realized gain —
    ///      both measured by the template and passed in (the audited trust root
    ///      for the award). Affiliate leg pays out immediately; the curator leg
    ///      goes into the fee-first-loss buffer (G) and releases VESTING_EPOCHS
    ///      later. Points ride the FULL leg values; the sacrifice multiplier is
    ///      applied inside PointsSystem off the same election state.
    function _settleCuratorLeg(uint256 curatorActual, uint256 ta, uint256 gain) internal {
        if (address(registry).code.length == 0) revert MissingContractCode(address(registry));
        // Affiliate leg (owner ruling 2026-08-20): a curator-declared share OF
        // THE CURATOR'S OWN fee. The protocol and user cuts are untouched.
        uint256 affCut = 0;
        address aff = curatorAffiliate;
        if (aff != address(0) && curatorAffiliateShareWad > 0) {
            affCut = curatorActual.mulDiv(curatorAffiliateShareWad, WAD);
        }
        uint256 curatorNet = curatorActual - affCut;

        // Fee-sacrifice (owner design 2026-08-20): each earner is paid (1 - r)
        // of their leg; the sacrificed share simply stays in backing (never
        // debited), boosting the vault's depositors. The end-of-settle
        // `lastSettledAssets` snapshot absorbs the retained amount.
        address ps = registry.pointsSystem();
        uint256 affPayout = _afterSacrifice(ps, aff, affCut);
        uint256 curatorPayout = _afterSacrifice(ps, curator, curatorNet);

        // Both legs leave user-backing. The affiliate leg pays out immediately;
        // the curator leg goes into the fee-first-loss buffer (G).
        _debitBacking(affPayout + curatorPayout);
        if (affPayout > 0) {
            IERC20(asset()).safeTransfer(aff, affPayout);
        }
        if (affCut > 0) emit CuratorAffiliateFeeSettled(aff, affPayout);
        if (curatorPayout > 0) {
            _bufferCuratorFee(curatorPayout);
        }
        emit CuratorFeeSettled(curator, curatorPayout);

        // RiskManager-class emission weight = dollar value EARNED by each actor
        // (gross of sacrifice), 1e18-normalized. Best-effort: points being
        // unwired or reverting must never brick a permissionless settle.
        if (ps != address(0)) {
            if (ps.code.length == 0) revert MissingContractCode(ps);
            uint256 scale = 10 ** (18 - ERC20(asset()).decimals());
            if (curatorNet > 0) {
                // HONEST measurement (S3): the L1 skin ratio = (registry bond +
                // time-weighted own-share value) ÷ managed TVL, and the L3 gain
                // ratio = realized gain ÷ managed TVL. Both by THIS audited
                // template, the same trust root as the award.
                uint256 skinRatioWad = _curatorSkinRatioWad(ta);
                uint256 gainRatioWad = ta == 0 ? 0 : gain.mulDiv(WAD, ta);
                try IPointsAwardable(ps).awardCuratorFee(
                    curator, curatorNet * scale, skinRatioWad, gainRatioWad
                ) {} catch {}
            }
            if (affCut > 0) {
                try IPointsAwardable(ps).awardAffiliateFee(
                    aff, affCut * scale, PointsSystem.Class.RiskManager
                ) {} catch {}
            }
        }
    }

    /// @dev Reduce a fee leg by the actor's active sacrifice ratio (the 2x
    ///      points toggle). No reduction when points are unwired or the leg is
    ///      zero. View — pure read of the election state.
    function _afterSacrifice(address ps, address actor, uint256 amount)
        internal
        view
        returns (uint256)
    {
        if (ps == address(0) || amount == 0) return amount;
        if (ps.code.length == 0) revert MissingContractCode(ps);
        return amount
            - amount.mulDiv(
                IPointsAwardable(ps).sacrificeRatioWad(actor, PointsSystem.Class.RiskManager), WAD
            );
    }

    // =================================================================
    // L3 realized-loss bridge (buffer-first → points forfeiture → bond slash)
    // =================================================================

    /// @dev The S3 loss bridge (doc §4 P1, load-bearing). Called only when
    ///      `ta < refAssets`. Steps: (1) buffered fees absorb the NEW loss
    ///      FIRST; (2) the honest loss ratio (new loss ÷ refAssets) forfeits the
    ///      curator's unvested RiskManager points and feeds the L3 decaying loss
    ///      score (`reportCuratorLoss`); (3) the registry slashes the vault's
    ///      bond pro-rata (`slashOnLoss`). `lastSettledAssets` is NOT lowered —
    ///      the implicit HWM keeps gating fee accrual until full recovery. Both
    ///      cross-organ calls are best-effort.
    function _handleRealizedLoss(uint256 ta, uint256 refAssets) internal {
        if (address(registry).code.length == 0) revert MissingContractCode(address(registry));
        uint256 newLoss = refAssets - ta; // refAssets > ta guaranteed by caller
        uint256 absorbed = _absorbLossFromBuffer(newLoss);

        uint256 lossRatioWad = newLoss.mulDiv(WAD, refAssets);

        address ps = registry.pointsSystem();
        address c = curator;
        if (ps.code.length != 0 && c != address(0)) {
            try IPointsAwardable(ps).reportCuratorLoss(c, lossRatioWad) {} catch {}
        }
        try registry.slashOnLoss(address(this), lossRatioWad) {} catch {}

        // Mark this depth as recognized (absorption raised ta by `absorbed`).
        lossFloorAssets = _managedTVL();
        emit RealizedLoss(newLoss, lossRatioWad, absorbed);
        _checkBacking();
    }

    /// @dev First-loss absorption: draw up to `loss` from the buffer, oldest
    ///      epoch bucket first, moving it into backing BEFORE user principal is
    ///      touched (G, doc §2). Asset stays in the vault — only the
    ///      classification changes.
    function _absorbLossFromBuffer(uint256 loss) internal returns (uint256 absorbed) {
        uint256 buf = feeBufferLedger;
        if (loss == 0 || buf == 0) return 0;
        absorbed = loss < buf ? loss : buf;
        uint256 remaining = absorbed;
        uint256 last = currentFeeEpoch();
        for (uint256 e = feeBufferHeadEpoch; remaining > 0 && e <= last; e++) {
            uint256 bucket = feeBufferByEpoch[e];
            if (bucket == 0) continue;
            uint256 take = remaining < bucket ? remaining : bucket;
            feeBufferByEpoch[e] = bucket - take;
            remaining -= take;
        }
        feeBufferLedger = buf - absorbed;
        _creditBacking(absorbed);
    }

    /// @dev Buffer a curator-fee leg into the current epoch's FIFO bucket. The
    ///      asset is already in the vault; only the ledgers move.
    function _bufferCuratorFee(uint256 amount) internal {
        uint256 e = currentFeeEpoch();
        feeBufferByEpoch[e] += amount;
        feeBufferLedger += amount;
        emit CuratorFeeBuffered(e, amount, feeBufferLedger);
    }

    // =================================================================
    // L1 skin accumulator + honest skin ratio
    // =================================================================

    /// @dev O(1) sliding-window TWA of the curator's own share balance. Called
    ///      with the balance HELD over the elapsed interval (pre-change balance
    ///      on a mint/burn; current balance at a settle read). A just-arrived
    ///      wash deposit contributes ~nothing (tiny dt vs `SKIN_WINDOW_S`).
    function _ageCuratorSkin(uint256 heldShares) internal {
        uint256 last = uint256(curatorSkinLastTs);
        if (last == 0) {
            curatorSkinLastTs = uint64(block.timestamp);
            curatorSkinTwShares = heldShares;
            return;
        }
        uint256 dt = block.timestamp - last;
        if (dt == 0) return;
        uint256 w = SKIN_WINDOW_S;
        if (dt >= w) {
            curatorSkinTwShares = heldShares;
        } else {
            curatorSkinTwShares = (curatorSkinTwShares * (w - dt) + heldShares * dt) / w;
        }
        curatorSkinLastTs = uint64(block.timestamp);
    }

    /// @dev Honest L1 skin ratio (WAD) = (registry bond + time-weighted
    ///      own-share value) ÷ managed TVL, all normalized to 1e18 ≈ $1. Ages
    ///      the accumulator to `now` first. Bond is already CDT-value WAD;
    ///      deposit-asset amounts are scaled up by `10^(18-decimals)`.
    function _curatorSkinRatioWad(uint256 managedTVL) internal returns (uint256) {
        if (managedTVL == 0) return 0;
        address c = curator;
        _ageCuratorSkin(c == address(0) ? 0 : balanceOf(c));
        uint256 twShares = curatorSkinTwShares;
        uint256 shareValue = twShares == 0 ? 0 : convertToAssets(twShares);
        uint256 scale = 10 ** (18 - ERC20(asset()).decimals());
        uint256 numeratorWad = registry.bondOf(address(this)) + shareValue * scale;
        uint256 managedWad = managedTVL * scale;
        return numeratorWad.mulDiv(WAD, managedWad);
    }

    // =================================================================
    // Profit baseline shifts (principal moves are neither gain nor loss)
    // =================================================================

    /// @dev Shift the profit baseline AND the recognized-loss floor (when
    ///      active) by a principal move — deposits, withdrawals, redemption
    ///      swaps, and buffer conversions are neither gains nor losses.
    function _baselineAdd(uint256 d) internal {
        lastSettledAssets += d;
        if (lossFloorAssets != 0) lossFloorAssets += d;
    }

    function _baselineSub(uint256 d) internal {
        lastSettledAssets = _zeroFloorSub(lastSettledAssets, d);
        uint256 f = lossFloorAssets;
        if (f != 0) lossFloorAssets = _zeroFloorSub(f, d);
    }

    function _zeroFloorSub(uint256 a, uint256 b) internal pure returns (uint256) {
        return a > b ? a - b : 0;
    }

    // =================================================================
    // Template seam (virtual hooks the venue/strategy layer implements)
    // =================================================================

    /// @dev The skin/gain-ratio denominator. VenueVault: `totalAssets()`.
    function _managedTVL() internal view virtual returns (uint256);

    /// @dev Move `amount` deposit-asset INTO user backing (first-loss draw).
    ///      VenueVault: `idleLedger += amount`.
    function _creditBacking(uint256 amount) internal virtual;

    /// @dev Remove `amount` realized deposit-asset FROM backing (curator pay).
    ///      VenueVault: `idleLedger -= amount`.
    function _debitBacking(uint256 amount) internal virtual;

    /// @dev State-vs-balance tripwire: real held balances must cover the
    ///      instant-liquidity ledgers. VenueVault: `_checkHeldLedgers`.
    function _checkBacking() internal view virtual;

    /// @dev Non-transferability guard (house rule). Called on every share
    ///      mint/burn/transfer; the template reverts its own
    ///      `SharesNotTransferable` on a real (from!=0 && to!=0) transfer.
    function _guardTransfer(address from, address to) internal view virtual;

    /// @dev Fee-cap guard: reverts the template's `CuratorFeeTooHigh` when a
    ///      declared WAD share exceeds `WAD`. Used by the curator-fee and
    ///      affiliate-share declarations.
    function _requireFeeWithinCap(uint256 wad) internal view virtual;
}
