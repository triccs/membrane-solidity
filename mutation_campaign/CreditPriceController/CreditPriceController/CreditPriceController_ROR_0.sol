// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ICreditPriceController} from "./interfaces/ICreditPriceController.sol";
import {ICDTOracle} from "./interfaces/ICDTOracle.sol";
import {ICapController} from "./interfaces/ICapController.sol";
import {MembraneMath} from "./lib/Math.sol";

/// @title  CreditPriceController
/// @notice Membrane's managed-float credit price controller. Owns the CDT
///         MINTING PRICE BANDS and a RAI-style redemption price, and accrues
///         them on an annualized basis once CDT crosses a 30% external ratio.
///
///         Asymmetric band (diverges from the original spec doc):
///         - price ABOVE ceiling → ceiling RISES at the redemption rate,
///           redemption price FALLS.
///         - price BELOW floor   → redemption price RISES; the floor is FROZEN.
///         - within band         → no movement (dead zone).
///
/// @dev    NO FIXED PEG / NO TARGET after activation: with the floor frozen and
///         a floating redemption price, the redemption price is the only
///         (floating) target. It IS consumed as the minting/valuation price by
///         Cdp, but the long-run target is intentionally open — flagged as
///         future work that does not block launch.
///
///         The controller never mutates CDP debt principal. It exposes the
///         redemption price as a VALUATION source only.
///
///         Fully one-way dependency: this contract reads the CDT oracle; the
///         oracle never reads this contract (its 4% cap is inter-source, not
///         band-anchored), so there is no read cycle.
contract CreditPriceController is ICreditPriceController {
    // =====================================================================
    // Constants
    // =====================================================================

    uint256 internal constant ONE = 1e18;
    uint256 internal constant PEG = 1e18;

    /// @notice External-ratio gate: dormant until the CapController 180-day
    ///         baseline TWAP reaches 30%. Sits ON TOP of CapController's own
    ///         10%/180-day activation (which keeps baselineTWAP=0 until then).
    ///         Derived from the IMF ~30% "structurally competitive" currency-
    ///         substitution threshold.
    uint256 public constant ACTIVATION_THRESHOLD = 30e16;

    /// @notice Annualized redemption-rate ceiling (15%). Caps how fast the
    ///         redemption price and ceiling can move per year even under total
    ///         oracle capture. Independent of the oracle's 4% inter-source cap.
    uint256 public constant REDEMPTION_RATE_CAP = 15e16;

    /// @notice Hard safety rails.
    uint256 public constant MAX_CEILING = 10e18; // ceiling ≤ 10× peg
    uint256 public constant MIN_REDEMPTION = 1e17; // redemption ≥ 0.1× peg
    uint256 public constant MAX_REDEMPTION = 10e18; // redemption ≤ 10× peg

    /// @notice Elapsed-time bound (anti miner-timestamp-manipulation).
    uint256 public constant MAX_ELAPSED = 7 days;

    uint256 internal constant SECONDS_PER_YEAR = 31_536_000;

    // =====================================================================
    // Immutables / wiring
    // =====================================================================

    ICapController public immutable capController;
    address public immutable owner;

    /// @notice CDT oracle; set once after deploy (the oracle is independently
    ///         deployable since it never reads this controller).
    ICDTOracle public oracle;

    // =====================================================================
    // State
    // =====================================================================

    uint256 public upperBand; // ceiling — monotone non-decreasing
    uint256 public lowerBand; // floor — frozen after construction
    uint256 public redemptionPrice; // RAI-style minting/valuation price
    uint256 public redemptionRate; // last computed annualized rate
    uint64 public lastPoke;
    bool public activated; // latches true once the 30% gate is crossed

    // =====================================================================
    // Events / errors
    // =====================================================================

    event OracleSet(address indexed oracle);
    event Activated(uint256 indexed timestamp, uint256 baselineTWAP);
    event Poked(
        uint256 indexed timestamp,
        uint256 price,
        uint256 redemptionRate,
        uint256 upperBand,
        uint256 redemptionPrice
    );

    error NotOwner();
    error ZeroAddress();
    error OracleAlreadySet();
    error BadSeed();

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    constructor(address capController_, address owner_, uint256 upperSeed, uint256 lowerSeed, uint256 redemptionSeed) {
        if (capController_ == address(0) || owner_ == address(0)) revert ZeroAddress();
        // Rails: floor ≤ peg ≤ ceiling ≤ MAX_CEILING; redemption within rails.
        if (
            lowerSeed <= 0 || lowerSeed > upperSeed || upperSeed > MAX_CEILING || redemptionSeed < MIN_REDEMPTION
                || redemptionSeed > MAX_REDEMPTION || lowerSeed > upperSeed || upperSeed > MAX_CEILING || redemptionSeed < MIN_REDEMPTION
                || redemptionSeed > MAX_REDEMPTION
        ) revert BadSeed();

        capController = ICapController(capController_);
        owner = owner_;
        upperBand = upperSeed;
        lowerBand = lowerSeed;
        redemptionPrice = redemptionSeed;
        lastPoke = uint64(block.timestamp);
    }

    // =====================================================================
    // Wiring
    // =====================================================================

    /// @notice One-shot oracle wiring.
    function setOracle(address oracle_) external onlyOwner {
        if (address(oracle) != address(0)) revert OracleAlreadySet();
        if (oracle_ == address(0)) revert ZeroAddress();
        oracle = ICDTOracle(oracle_);
        emit OracleSet(oracle_);
    }

    // =====================================================================
    // Activation
    // =====================================================================

    /// @notice Latch activation if the baseline TWAP has crossed 30%.
    ///         Permissionless; also invoked inside `poke()`.
    function syncActivation() external returns (bool) {
        return _checkActivation();
    }

    function _checkActivation() internal returns (bool) {
        if (activated) return true;
        (,, uint256 baselineTWAP,,) = capController.getStateView();
        if (baselineTWAP >= ACTIVATION_THRESHOLD) {
            activated = true;
            emit Activated(block.timestamp, baselineTWAP);
            return true;
        }
        return false;
    }

    // =====================================================================
    // Accrual
    // =====================================================================

    /// @inheritdoc ICreditPriceController
    function poke() external {
        if (!_checkActivation()) return;
        if (address(oracle) == address(0)) return;

        (uint256 price, bool ready) = oracle.getPrice();
        if (!ready) return;

        (,, uint256 extRatio,,) = capController.getStateView();

        uint256 elapsed = block.timestamp - lastPoke;
        if (elapsed > MAX_ELAPSED) elapsed = MAX_ELAPSED;

        uint256 rate = 0;

        if (price > upperBand) {
            // Above ceiling: ceiling rises, redemption price falls.
            uint256 devRate = MembraneMath.mulRatio(price - upperBand, ONE, upperBand);
            rate = _capRate(MembraneMath.mulRatio(devRate, extRatio, ONE));
            uint256 delta = MembraneMath.mulRatio(rate, elapsed, SECONDS_PER_YEAR);

            uint256 up = upperBand + MembraneMath.mulRatio(upperBand, delta, ONE);
            if (up > MAX_CEILING) up = MAX_CEILING;
            upperBand = up; // monotone non-decreasing

            uint256 down = MembraneMath.mulRatio(redemptionPrice, delta, ONE);
            uint256 newRp = redemptionPrice > down ? redemptionPrice - down : 0;
            if (newRp < MIN_REDEMPTION) newRp = MIN_REDEMPTION;
            redemptionPrice = newRp;
        } else if (price < lowerBand) {
            // Below floor: redemption price rises; floor unchanged.
            uint256 devRate = MembraneMath.mulRatio(lowerBand - price, ONE, lowerBand);
            rate = _capRate(MembraneMath.mulRatio(devRate, extRatio, ONE));
            uint256 delta = MembraneMath.mulRatio(rate, elapsed, SECONDS_PER_YEAR);

            uint256 newRp = redemptionPrice + MembraneMath.mulRatio(redemptionPrice, delta, ONE);
            if (newRp > MAX_REDEMPTION) newRp = MAX_REDEMPTION;
            redemptionPrice = newRp;
        }
        // else: within band → no movement.

        redemptionRate = rate;
        lastPoke = uint64(block.timestamp);
        emit Poked(block.timestamp, price, rate, upperBand, redemptionPrice);
    }

    function _capRate(uint256 r) internal pure returns (uint256) {
        return r > REDEMPTION_RATE_CAP ? REDEMPTION_RATE_CAP : r;
    }

    // =====================================================================
    // Views
    // =====================================================================

    /// @inheritdoc ICreditPriceController
    function getRedemptionRate() external view returns (uint256) {
        return activated ? redemptionRate : 0;
    }

    /// @inheritdoc ICreditPriceController
    function getRedemptionPrice() external view returns (uint256) {
        return redemptionPrice;
    }

    /// @inheritdoc ICreditPriceController
    function getBandEdges() external view returns (uint256 upper, uint256 lower) {
        return (upperBand, lowerBand);
    }

    /// @inheritdoc ICreditPriceController
    function isActivated() external view returns (bool) {
        return activated;
    }

    /// @inheritdoc ICreditPriceController
    function getState()
        external
        view
        returns (
            uint256 upper,
            uint256 lower,
            uint256 redemptionPrice_,
            uint256 redemptionRate_,
            uint64 lastPoke_,
            bool activated_
        )
    {
        return (upperBand, lowerBand, redemptionPrice, redemptionRate, lastPoke, activated);
    }
}
