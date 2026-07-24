// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC4626} from "@openzeppelin/contracts/interfaces/IERC4626.sol";

import {CuratorVault} from "../CuratorVault.sol";

/// @title  RotationStrategist  (W7 Template 1 — deployment-rotation rule vault)
/// @notice A zero-discretion ALLOCATOR for a standard `CuratorVault`. Wired as
///         the vault's allocator (`setIsAllocator`), it turns the vault into a
///         rule-based venue-rotation vault WITHOUT any change to the frozen
///         `CuratorVault` core — the automation lives entirely here (HP-58(1),
///         `docs/DEPLOYMENT-VAULT-HONEYPOT-DESIGN.md` §A12). PORT-ONLY (N4).
///
///         ── ZERO-DISCRETION RULE (HP-55/56) ──
///         Every rule parameter — the venue set, the rebalance cadence, and the
///         max shift per crank — is fixed at CONSTRUCTION and can never change:
///         there is NO owner, NO guardian, NO setter of any kind on this
///         contract. The only mutating entrypoints are the two PERMISSIONLESS
///         cranks (`rotate`, `syncSupplyQueue`). "The rule IS the curator."
///
///         ── THE RULE ──
///         `rotate()` samples each venue's ERC-4626 share rate
///         (`convertToAssets(1e18)`), computes the TRAILING REALIZED yield of
///         each venue since the last snapshot, and shifts capital from the
///         WORST-performing venue toward the BEST-performing one via
///         `CuratorVault.reallocate(...)` — always within the vault's per-venue
///         caps and never exceeding the source venue's instant liquidity, so
///         the vault's net-zero reallocation invariant always holds. The move
///         is bounded to `maxShiftBps` of total deployed capital per crank and
///         gated by `cadence` so the crank cannot be spammed to churn.
///         Deterministic tie-break: lower venue address wins.
contract RotationStrategist {
    uint256 internal constant WAD = 1e18;
    uint256 internal constant BPS = 1e4;
    uint256 internal constant YEAR = 365 days;

    // =================================================================
    // Immutable rule parameters (set once, no setters — HP-55)
    // =================================================================

    /// @notice The CuratorVault this strategist allocates for. Immutable.
    CuratorVault public immutable vault;

    /// @notice Rebalance cadence — minimum seconds between `rotate()` calls.
    uint64 public immutable cadence;

    /// @notice Max fraction (bps) of total deployed capital shifted per crank.
    uint256 public immutable maxShiftBps;

    /// @notice Deploy timestamp (baseline for the net-APY performance view).
    uint64 public immutable inception;

    /// @dev The rotation venue set. Written ONCE in the constructor and never
    ///      mutated — there is no function that touches it. `_venues`/`_isVenue`
    ///      encode the immutable set (an array field cannot be `immutable`).
    address[] private _venues;
    mapping(address => bool) private _isVenue;

    // =================================================================
    // Snapshots + performance record (HP-57)
    // =================================================================

    /// @notice Per-venue share-rate snapshot at the last rotate (or inception).
    mapping(address => uint256) public snapSharePrice;
    /// @notice Timestamp of the last snapshot (shared across venues).
    uint64 public lastSnapshotTime;
    /// @notice Timestamp of the last successful `rotate()`.
    uint64 public lastRotate;
    /// @notice Number of executed rotations.
    uint64 public rotateCount;

    /// @notice High-water mark of the vault share price (WAD), for drawdown.
    uint256 public highWaterSharePrice;
    /// @notice Vault share price (WAD) at inception (net-APY baseline).
    uint256 public inceptionSharePrice;

    // =================================================================
    // Events / errors
    // =================================================================

    event Rotated(
        address indexed from,
        address indexed to,
        uint256 amount,
        uint256 fromYieldWad,
        uint256 toYieldWad,
        uint64 rotateCount
    );
    event SupplyQueueSynced(address[] venues);

    error NoVenues();
    error CadenceNotElapsed(uint64 readyAt);
    error NoProfitableShift();

    // =================================================================
    // Constructor — the ONLY place rule parameters are set
    // =================================================================

    constructor(CuratorVault vault_, address[] memory venues_, uint64 cadence_, uint256 maxShiftBps_) {
        if (venues_.length < 2) revert NoVenues();
        require(address(vault_) != address(0), "vault=0");
        require(cadence_ > 0, "cadence=0");
        require(maxShiftBps_ > 0 && maxShiftBps_ <= BPS, "shift range");

        vault = vault_;
        cadence = cadence_;
        maxShiftBps = maxShiftBps_;
        inception = uint64(block.timestamp);
        lastSnapshotTime = uint64(block.timestamp);

        for (uint256 i = 0; i < venues_.length; i++) {
            address v = venues_[i];
            require(v != address(0) && !_isVenue[v], "bad venue");
            _isVenue[v] = true;
            _venues.push(v);
            snapSharePrice[v] = _sharePrice(v);
        }

        inceptionSharePrice = _vaultSharePrice();
        highWaterSharePrice = inceptionSharePrice;
    }

    // =================================================================
    // Crank 1: rotate (permissionless)
    // =================================================================

    /// @notice PERMISSIONLESS rule crank. Shift `maxShiftBps` of deployed
    ///         capital from the venue with the lowest trailing realized yield
    ///         to the one with the highest, within caps + instant liquidity.
    ///         Cadence-guarded; deterministic. Anyone may call.
    /// @dev    Reverts `NoProfitableShift` when no strictly-improving move
    ///         exists — a pure no-op (no state written), so the trailing window
    ///         simply extends until a profitable shift appears. State (snapshots,
    ///         cadence clock, performance) advances ONLY on a committed shift.
    function rotate() external {
        uint64 readyAt = lastRotate == 0 ? inception : lastRotate;
        readyAt += cadence;
        if (block.timestamp < readyAt) revert CadenceNotElapsed(readyAt);

        uint256 len = _venues.length;

        // [1] Realized yield of each venue since the last snapshot (growth
        //     ratio, WAD). Elapsed time is common to all venues, so the raw
        //     growth ratio is a valid cross-venue ranking key. Rank WITHOUT
        //     writing state (a no-profitable-shift call must not consume the
        //     cadence nor re-baseline). Tie-break: the immutable venue-set
        //     order (first-inserted wins) — deterministic and frozen.
        uint256[] memory cur = new uint256[](len);
        uint256 bestYield;
        uint256 worstYield = type(uint256).max;
        address best;
        address worst;
        for (uint256 i = 0; i < len; i++) {
            address v = _venues[i];
            cur[i] = _sharePrice(v);
            uint256 prev = snapSharePrice[v];
            uint256 y = (prev == 0 || cur[i] <= prev) ? 0 : ((cur[i] - prev) * WAD) / prev;

            // Best = highest yield WITH cap headroom (strict `>` ⇒ insertion
            // order breaks ties).
            if ((best == address(0) || y > bestYield) && _headroom(v) > 0) {
                bestYield = y;
                best = v;
            }
            // Worst = lowest yield WITH a live position to move.
            if ((worst == address(0) || y < worstYield) && _venuePos(v) > 0) {
                worstYield = y;
                worst = v;
            }
        }

        // [2] Nothing to do if we cannot form a strictly-improving move.
        if (best == address(0) || worst == address(0) || best == worst || bestYield <= worstYield) {
            revert NoProfitableShift();
        }

        // [3] Size the shift: bounded by maxShiftBps of total deployed, the
        //     worst venue's position AND its instant liquidity, and the best
        //     venue's remaining cap headroom. All four keep the vault's
        //     net-zero reallocation invariant satisfiable (withdraw==supply).
        uint256 amount = (_totalDeployed() * maxShiftBps) / BPS;
        amount = _min(amount, _venuePos(worst));
        amount = _min(amount, _venueLiquid(worst));
        amount = _min(amount, _headroom(best));
        if (amount == 0) revert NoProfitableShift();

        // [4] Reallocate: worst DOWN by `amount`, best UP by `amount`.
        CuratorVault.Reallocation[] memory rz = new CuratorVault.Reallocation[](2);
        rz[0] = CuratorVault.Reallocation({venue: worst, targetAssets: _venuePos(worst) - amount});
        rz[1] = CuratorVault.Reallocation({venue: best, targetAssets: _venuePos(best) + amount});
        vault.reallocate(rz);

        // [5] Commit: re-baseline snapshots, advance the cadence clock + record.
        for (uint256 i = 0; i < len; i++) {
            snapSharePrice[_venues[i]] = cur[i];
        }
        lastSnapshotTime = uint64(block.timestamp);
        lastRotate = uint64(block.timestamp);
        rotateCount++;
        _recordPerformance();
        emit Rotated(worst, best, amount, worstYield, bestYield, rotateCount);
    }

    // =================================================================
    // Crank 2: syncSupplyQueue (permissionless, idempotent)
    // =================================================================

    /// @notice PERMISSIONLESS. Set the vault's supply queue to the immutable
    ///         rotation venue set (only venues whose cap is live). Used once at
    ///         bootstrap after the deploy-time cap timelock elapses, and safe to
    ///         call again — it always writes the same fixed venue order.
    function syncSupplyQueue() external {
        uint256 len = _venues.length;
        uint256 n;
        for (uint256 i = 0; i < len; i++) {
            if (vault.venueCap(_venues[i]) > 0) n++;
        }
        address[] memory q = new address[](n);
        uint256 k;
        for (uint256 i = 0; i < len; i++) {
            if (vault.venueCap(_venues[i]) > 0) {
                q[k++] = _venues[i];
            }
        }
        vault.setSupplyQueue(q);
        emit SupplyQueueSynced(q);
    }

    // =================================================================
    // Performance view (HP-57) — reuses the lens/read pattern
    // =================================================================

    struct Performance {
        uint256 netRealizedApyWad; // annualized vault share-price growth
        uint256 drawdownWad; // decline from the share-price high-water
        uint64 lastRotate;
        uint64 rotateCount;
        uint256 currentSharePrice;
    }

    function performance() external view returns (Performance memory p) {
        uint256 sp = _vaultSharePrice();
        p.currentSharePrice = sp;
        p.lastRotate = lastRotate;
        p.rotateCount = rotateCount;

        uint256 elapsed = block.timestamp - inception;
        if (elapsed > 0 && inceptionSharePrice > 0 && sp > inceptionSharePrice) {
            uint256 growth = ((sp - inceptionSharePrice) * WAD) / inceptionSharePrice;
            p.netRealizedApyWad = (growth * YEAR) / elapsed;
        }
        uint256 hw = highWaterSharePrice;
        if (hw > 0 && sp < hw) {
            p.drawdownWad = ((hw - sp) * WAD) / hw;
        }
    }

    /// @notice The immutable rotation venue set.
    function venues() external view returns (address[] memory) {
        return _venues;
    }

    function venuesLength() external view returns (uint256) {
        return _venues.length;
    }

    function isVenue(address v) external view returns (bool) {
        return _isVenue[v];
    }

    // =================================================================
    // Internal helpers
    // =================================================================

    function _recordPerformance() internal {
        uint256 sp = _vaultSharePrice();
        if (sp > highWaterSharePrice) highWaterSharePrice = sp;
    }

    /// @dev Venue share rate: assets per 1e18 shares. 0 on a reverting venue
    ///      (never over-states, so a bricked venue ranks as zero-yield).
    function _sharePrice(address venue) internal view returns (uint256) {
        try IERC4626(venue).convertToAssets(WAD) returns (uint256 v) {
            return v;
        } catch {
            return 0;
        }
    }

    /// @dev Vault share price (assets per 1e18 vault shares), for the net-APY
    ///      performance view. Uses the vault's own 4626 conversion.
    function _vaultSharePrice() internal view returns (uint256) {
        try IERC4626(address(vault)).convertToAssets(WAD) returns (uint256 v) {
            return v;
        } catch {
            return 0;
        }
    }

    /// @dev The vault's position value in `venue` (deposit-asset units).
    function _venuePos(address venue) internal view returns (uint256) {
        try IERC4626(venue).balanceOf(address(vault)) returns (uint256 bal) {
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

    /// @dev The vault's instant-withdrawable liquidity from `venue`.
    function _venueLiquid(address venue) internal view returns (uint256) {
        try IERC4626(venue).maxWithdraw(address(vault)) returns (uint256 v) {
            return v;
        } catch {
            return 0;
        }
    }

    /// @dev Remaining cap headroom for `venue` (cap − current position).
    function _headroom(address venue) internal view returns (uint256) {
        uint256 cap = vault.venueCap(venue);
        uint256 pos = _venuePos(venue);
        return cap > pos ? cap - pos : 0;
    }

    /// @dev Total capital deployed across the rotation venue set.
    function _totalDeployed() internal view returns (uint256 total) {
        uint256 len = _venues.length;
        for (uint256 i = 0; i < len; i++) {
            total += _venuePos(_venues[i]);
        }
    }

    function _min(uint256 a, uint256 b) internal pure returns (uint256) {
        return a < b ? a : b;
    }
}
