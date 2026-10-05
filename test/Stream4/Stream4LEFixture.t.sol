// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {
    LiquidationEngine,
    ILiquidationPositionView,
    ICdpDeploymentVenueView
} from "../../contracts/LiquidationEngine.sol";
import {MembraneToken} from "../../contracts/lib/Tokenfactory.sol";

/// @notice Combined position view + deployment-venue view used by the
///         Stream-4 LE tests. Lets us stress every branch of
///         `_step1_5_venueRecall` without standing up a real CDP.
contract MockPositionAndVenueView is ILiquidationPositionView, ICdpDeploymentVenueView {
    // --- ILiquidationPositionView storage ---
    uint256 internal _totalDebt;
    uint256 internal _creditPrice;
    uint256 internal _venueRecall;
    bytes32[] internal _assets;
    uint256[] internal _amounts;
    uint256[] internal _ratios;
    uint256[] internal _prices;
    uint256 internal _avgMaxLtv;
    uint256 internal _avgMaxBorrowLtv;
    uint256 internal _avgMaxThresholdToDelay;
    uint256 internal _currentLtv;
    bool internal _anyAssetFrozen;
    uint256 internal _sellWall;

    // --- ICdpDeploymentVenueView storage ---
    mapping(uint256 => DeploymentVenue[]) internal _deployedTo;
    mapping(address => uint64) internal _banned;

    // --- recall sinks ---
    struct RecallCall { uint256 positionId; address venue; uint256 amount; }
    RecallCall[] public recallHistory;
    struct FailCall { uint256 positionId; address venue; }
    FailCall[] public failHistory;

    // Tracks the CDT token so applyVenueRecall can simulate burning /
    // forwarding. Our tests just count deltas — no need to mutate.
    function setDebt(uint256 td, uint256 cp, uint256 vra) external {
        _totalDebt = td; _creditPrice = cp; _venueRecall = vra;
    }

    function setCollateral(
        bytes32[] memory assets, uint256[] memory amounts, uint256[] memory ratios, uint256[] memory prices,
        uint256 avgMaxLtv, uint256 avgMaxBorrowLtv, uint256 avgMaxThresholdToDelay, uint256 currentLtv, bool frozen
    ) external {
        delete _assets; delete _amounts; delete _ratios; delete _prices;
        for (uint256 i = 0; i < assets.length; ++i) {
            _assets.push(assets[i]); _amounts.push(amounts[i]); _ratios.push(ratios[i]); _prices.push(prices[i]);
        }
        _avgMaxLtv = avgMaxLtv; _avgMaxBorrowLtv = avgMaxBorrowLtv;
        _avgMaxThresholdToDelay = avgMaxThresholdToDelay; _currentLtv = currentLtv;
        _anyAssetFrozen = frozen;
    }

    function pushVenue(uint256 positionId, address venue, uint256 deployedAmount) external {
        _deployedTo[positionId].push(DeploymentVenue({venue: venue, deployedAmount: deployedAmount}));
    }

    function setBan(address venue, uint64 untilTs) external { _banned[venue] = untilTs; }

    function recallHistoryLength() external view returns (uint256) { return recallHistory.length; }
    function failHistoryLength() external view returns (uint256) { return failHistory.length; }

    // --- ILiquidationPositionView impl ---
    function positionDebt(uint256, address) external view returns (uint256, uint256, uint256) {
        return (_totalDebt, _creditPrice, _venueRecall);
    }
    // N4: `venueCount` MUST mirror `getDeployedTo(positionId).length` exactly
    // — it is what the engine now gates step 1.5 on. Derived from the same
    // `_deployedTo` mapping `getDeployedTo` reads, never from the independently
    // settable `_venueRecall`, so `pushVenue` alone is enough to keep a venue
    // test on the recall path.
    function accrueAndReadDebt(uint256 positionId, address) external returns (uint256, uint256, uint256, uint256) {
        return (_totalDebt, _creditPrice, _venueRecall, _deployedTo[positionId].length);
    }
    function positionCollateral(uint256, address) external view returns (
        bytes32[] memory, uint256[] memory, uint256[] memory, uint256[] memory,
        uint256, uint256, uint256, uint256, bool
    ) {
        return (_assets, _amounts, _ratios, _prices,
                _avgMaxLtv, _avgMaxBorrowLtv, _avgMaxThresholdToDelay, _currentLtv, _anyAssetFrozen);
    }
    function sellWallAbsorb(uint256, address) external view returns (uint256) { return _sellWall; }
    function setSellWall(uint256 v) external { _sellWall = v; }

    // --- ICdpDeploymentVenueView impl ---
    function getDeployedTo(uint256 positionId) external view returns (DeploymentVenue[] memory list) {
        DeploymentVenue[] storage src = _deployedTo[positionId];
        list = new DeploymentVenue[](src.length);
        for (uint256 i = 0; i < src.length; ++i) list[i] = src[i];
    }
    function globalVenueBannedUntil(address venue) external view returns (uint64) { return _banned[venue]; }
    function applyVenueRecall(uint256 positionId, address venue, uint256 amount) external {
        recallHistory.push(RecallCall({positionId: positionId, venue: venue, amount: amount}));
    }
    function markVenueLiquidationFailed(uint256 positionId, address venue) external {
        failHistory.push(FailCall({positionId: positionId, venue: venue}));
        _banned[venue] = uint64(block.timestamp + 1 days);
        // Remove from deployedTo list to mirror CDP behavior.
        DeploymentVenue[] storage src = _deployedTo[positionId];
        for (uint256 i = 0; i < src.length; ++i) {
            if (src[i].venue == venue) {
                src[i] = src[src.length - 1];
                src.pop();
                break;
            }
        }
    }
}

abstract contract Stream4LEFixture is Test {
    LiquidationEngine internal engine;
    MockPositionAndVenueView internal view_;
    MembraneToken internal cdt;

    address internal constant OWNER = address(0xA11CE);
    address internal constant GOV = address(0xB0B);
    address internal constant LIQUIDATOR = address(0x1111);
    address internal constant POS_OWNER = address(0x2222);

    bytes32 internal constant ATOM = bytes32("ATOM");
    bytes32 internal constant CDT_DENOM = bytes32("cdt");

    function setUp() public virtual {
        // Engine constructor params chosen so liqFee + delay + creditDenom
        // are valid.
        engine = new LiquidationEngine(OWNER, GOV, 5e16, 28800, CDT_DENOM);
        view_ = new MockPositionAndVenueView();
        cdt = new MembraneToken("CDT", "CDT", OWNER);

        vm.startPrank(OWNER);
        engine.initialize(
            address(0),         // badDebtSink
            address(0),         // debtAuction
            address(0),         // feeExtractor
            address(0),         // liqQueue
            address(view_),     // positionView (implements both interfaces)
            address(0),         // protocolFeeRecipient
            address(0)          // transmuterAssign
        );
        engine.setCdtToken(IERC20(address(cdt)));
        cdt.grantRole(cdt.MINTER_ROLE(), OWNER);
        vm.stopPrank();
    }

    function _mintCdt(address to, uint256 amount) internal {
        vm.prank(OWNER);
        cdt.mint(to, amount);
    }

    /// @dev OQ-18 (owner 2026-10-05): Step 1.5 asks only for the liquidation
    ///      amount. On `_stageSolventCollateral` (100 units @ $1, max and borrow
    ///      LTV 70%, engine liqFee 5%, no gas stipend) every debt the tests use
    ///      is deeply past the line by RAW ratio (500 / 100 = 5x), so the ramp
    ///      is capped at 20% and the fee base at the $100 of collateral: fee =
    ///      0.25 x 100 = 25. The ask that lands at B after that fee is
    ///      debt − 0.7 x (100 − 25) = debt − 52.5. (The canned `currentLtv` 0
    ///      only steers Step 2's lane; the ask reads amounts x prices.)
    uint256 internal constant SOLVENT_STAGE_ASK_DISCOUNT = 525e17;

    function _stageSolventCollateral() internal {
        // Configure the position view with a collateral snapshot that
        // routes through Step 2 as `TimerStarted` (currentLtv 0 ≤
        // threshold) so the cascade unwinds cleanly after Step 1.5. The
        // Step-1.5 deltas are visible in the position-view's recall
        // history.
        bytes32[] memory assets = new bytes32[](1); assets[0] = ATOM;
        uint256[] memory amounts = new uint256[](1); amounts[0] = 100e18;
        uint256[] memory ratios = new uint256[](1); ratios[0] = 1e18;
        uint256[] memory prices = new uint256[](1); prices[0] = 1e18;
        view_.setCollateral(
            assets, amounts, ratios, prices,
            7e17,     // avgMaxLtv
            7e17,     // avgMaxBorrowLtv
            95e16,    // avgMaxThresholdToDelay
            0,        // currentLtv
            false
        );
    }

    function _stageInsolventCollateral(uint256 collateralAmount) internal {
        // Insolvent snapshot: currentLtv 200% clears the immediate threshold
        // (0.7 * 1.95 = 1.365e18) so Step 2 classifies `Immediate` and the
        // full cascade runs. The mock's currentLtv is canned — decoupled from
        // the amounts — so `collateralAmount` can be set below the debt to
        // model a genuinely under-collateralised position.
        bytes32[] memory assets = new bytes32[](1); assets[0] = ATOM;
        uint256[] memory amounts = new uint256[](1); amounts[0] = collateralAmount;
        uint256[] memory ratios = new uint256[](1); ratios[0] = 1e18;
        uint256[] memory prices = new uint256[](1); prices[0] = 1e18;
        view_.setCollateral(
            assets, amounts, ratios, prices,
            7e17,     // avgMaxLtv
            7e17,     // avgMaxBorrowLtv
            95e16,    // avgMaxThresholdToDelay
            2e18,     // currentLtv — 200%, deep insolvency
            false
        );
    }
}
