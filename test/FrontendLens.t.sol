// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {FrontendLens} from "../contracts/lens/FrontendLens.sol";
import {Collateral} from "../contracts/Collateral.sol";
import {Auction} from "../contracts/Auction.sol";
import {MembraneToken} from "../contracts/lib/Tokenfactory.sol";

/// @title  MockCdp
/// @notice Minimal stand-in for `contracts/Cdp.sol`, replicating ONLY the
///         public view surface the lens reads (verified against the real
///         signatures: `assetToken` Cdp.sol:387, `supplyCapIndex` Cdp.sol:283,
///         `supplyCaps` Cdp.sol:282 with struct Cdp.sol:214-219). Deploying a
///         full Cdp requires its heavy `ConstructorParams` (Cdp.sol:703); the
///         lens only cares about these three getters, so a mock keeps the unit
///         test focused. The auto-generated getters here have the SAME ABI
///         selectors/return shapes as the real Cdp.
contract MockCdp {
    struct SupplyCap {
        bytes32 asset_denom;
        uint256 cap;
        uint256 current;
        uint256 debt_total;
    }

    mapping(bytes32 => address) public assetToken;
    mapping(bytes32 => uint256) public supplyCapIndex; // 1-based; 0 = absent
    SupplyCap[] public supplyCaps;

    function setAssetToken(bytes32 denom, address token) external {
        assetToken[denom] = token;
    }

    function registerSupplyCap(bytes32 denom, uint256 cap, uint256 current) external {
        supplyCaps.push(SupplyCap({asset_denom: denom, cap: cap, current: current, debt_total: 0}));
        supplyCapIndex[denom] = supplyCaps.length; // 1-based
    }
}

contract FrontendLensTest is Test {
    FrontendLens internal lens;
    Collateral internal col;
    MockCdp internal cdp;
    Auction internal auction;
    MembraneToken internal cdtToken;

    address internal constant OWNER = address(0xA11CE);
    address internal constant GOV = address(0xB0B);

    bytes32 internal constant WETH = bytes32("WETH");
    bytes32 internal constant WBTC = bytes32("WBTC");
    bytes32 internal constant CDT = bytes32("CDT");
    bytes32 internal constant MBRN = bytes32("MBRN");

    address internal constant WETH_TOKEN = address(0xE711);
    address internal constant WBTC_TOKEN = address(0xB7C0);

    function _params(bytes32 denom, uint256 tempLtv) internal pure returns (Collateral.AssetParams memory p) {
        p.denom = denom;
        p.temp_ltv = tempLtv;
        p.max_threshold_to_delay = 95e16;
        p.oracle_source = address(0xFEED);
        p.enabled = true;
        p.onboarding_window_end = 0;
    }

    /// @dev Deploy a Collateral seeded with `genesis`, plus a fresh MockCdp and
    ///      Auction, then wire a lens over the three.
    function _deploy(Collateral.AssetParams[] memory genesis) internal {
        col = new Collateral(OWNER, GOV, genesis);
        cdp = new MockCdp();

        cdtToken = new MembraneToken("CDT", "CDT", OWNER);
        Auction.Config memory cfg = Auction.Config({
            mbrnDenom: MBRN,
            cdtDenom: CDT,
            desiredAsset: WETH,
            positionsContract: address(0xCAFE),
            stakingContract: address(0xBEEF),
            twapTimeframeM: 60,
            initialDiscount: 3e16,
            discountIncreaseTimeframeS: 60,
            discountIncrease: 1e16,
            sendToStakers: false,
            delayWindowM: 60
        });
        auction = new Auction(OWNER, GOV, IERC20(address(cdtToken)), cfg);

        lens = new FrontendLens(address(col), address(cdp), address(auction));
    }

    /// @dev The multi-asset fixture used by most tests: WETH + WBTC genesis,
    ///      tokens + supply caps wired on the CDP, WBTC left cap-less.
    function _deployMultiAsset() internal {
        Collateral.AssetParams[] memory genesis = new Collateral.AssetParams[](2);
        genesis[0] = _params(WETH, 8e17);
        genesis[1] = _params(WBTC, 7e17);
        _deploy(genesis);

        cdp.setAssetToken(WETH, WETH_TOKEN);
        cdp.setAssetToken(WBTC, WBTC_TOKEN);
        // Only WETH gets a supply cap; WBTC intentionally has none.
        cdp.registerSupplyCap(WETH, 1_000e18, 250e18);
    }

    // -----------------------------------------------------------------
    // getAllCollateralParams — empty list
    // -----------------------------------------------------------------

    function test_GetAllCollateralParams_EmptyList() public {
        Collateral.AssetParams[] memory genesis = new Collateral.AssetParams[](0);
        _deploy(genesis);

        FrontendLens.CollateralParams[] memory out = lens.getAllCollateralParams();
        assertEq(out.length, 0);
    }

    // -----------------------------------------------------------------
    // getAllCollateralParams — multi-asset correctness vs direct reads
    // -----------------------------------------------------------------

    function test_GetAllCollateralParams_MultiAsset() public {
        _deployMultiAsset();

        FrontendLens.CollateralParams[] memory out = lens.getAllCollateralParams();
        assertEq(out.length, 2);

        // Row 0 — WETH (registration order preserved via assetList()).
        FrontendLens.CollateralParams memory weth = out[0];
        assertEq(weth.denom, WETH);
        assertEq(weth.token, WETH_TOKEN);
        assertEq(weth.token, cdp.assetToken(WETH)); // matches direct read
        assertEq(weth.currentMaxLTV, col.currentMaxLTV(WETH));
        assertEq(weth.currentMaxLTV, 8e17); // genesis, no oracle ⇒ temp_ltv
        assertEq(weth.tempLtv, 8e17);
        assertEq(weth.maxThresholdToDelay, 95e16);
        assertTrue(weth.enabled);
        assertFalse(weth.isInOnboarding); // genesis
        assertEq(weth.onboardingWindowEnd, 0);
        assertTrue(weth.supplyCapRegistered);
        assertEq(weth.supplyCap, 1_000e18);
        assertEq(weth.currentSupply, 250e18);

        // Row 1 — WBTC (no supply cap registered).
        FrontendLens.CollateralParams memory wbtc = out[1];
        assertEq(wbtc.denom, WBTC);
        assertEq(wbtc.token, WBTC_TOKEN);
        assertEq(wbtc.currentMaxLTV, 7e17);
        assertFalse(wbtc.supplyCapRegistered);
        assertEq(wbtc.supplyCap, 0);
        assertEq(wbtc.currentSupply, 0);
    }

    function test_GetAllCollateralParams_UnregisteredTokenIsZero() public {
        // Genesis asset whose ERC20 was never registered on the CDP.
        Collateral.AssetParams[] memory genesis = new Collateral.AssetParams[](1);
        genesis[0] = _params(WETH, 8e17);
        _deploy(genesis);

        FrontendLens.CollateralParams[] memory out = lens.getAllCollateralParams();
        assertEq(out.length, 1);
        assertEq(out[0].token, address(0));
    }

    // -----------------------------------------------------------------
    // getCollateralParamsRange — pagination fallback
    // -----------------------------------------------------------------

    function test_GetCollateralParamsRange_Pages() public {
        _deployMultiAsset();

        FrontendLens.CollateralParams[] memory first = lens.getCollateralParamsRange(0, 1);
        assertEq(first.length, 1);
        assertEq(first[0].denom, WETH);

        FrontendLens.CollateralParams[] memory second = lens.getCollateralParamsRange(1, 1);
        assertEq(second.length, 1);
        assertEq(second[0].denom, WBTC);

        // count overruns end ⇒ clamped.
        FrontendLens.CollateralParams[] memory rest = lens.getCollateralParamsRange(1, 100);
        assertEq(rest.length, 1);

        // start past end ⇒ empty.
        FrontendLens.CollateralParams[] memory none = lens.getCollateralParamsRange(2, 10);
        assertEq(none.length, 0);
    }

    // -----------------------------------------------------------------
    // tokenOf / denomOf
    // -----------------------------------------------------------------

    function test_TokenOf_ForwardMapping() public {
        _deployMultiAsset();
        assertEq(lens.tokenOf(WETH), WETH_TOKEN);
        assertEq(lens.tokenOf(WBTC), WBTC_TOKEN);
        assertEq(lens.tokenOf(bytes32("NOPE")), address(0));
    }

    function test_DenomOf_ReverseScan() public {
        _deployMultiAsset();
        assertEq(lens.denomOf(WETH_TOKEN), WETH);
        assertEq(lens.denomOf(WBTC_TOKEN), WBTC);
    }

    function test_DenomOf_UnknownTokenReturnsZero() public {
        _deployMultiAsset();
        assertEq(lens.denomOf(address(0xDEAD)), bytes32(0));
    }

    function test_DenomOf_ZeroAddressReturnsZero() public {
        _deployMultiAsset();
        // Guard: an all-zero query must NOT match unregistered denoms.
        assertEq(lens.denomOf(address(0)), bytes32(0));
    }

    // -----------------------------------------------------------------
    // liveFeeAuctions — probe incl. none-live case
    // -----------------------------------------------------------------

    function test_LiveFeeAuctions_NoneLive() public {
        _deployMultiAsset();
        FrontendLens.LiveAuction[] memory live = lens.liveFeeAuctions();
        assertEq(live.length, 0);
    }

    function test_LiveFeeAuctions_MultipleLive() public {
        _deployMultiAsset();

        // Start fee auctions as OWNER. feeAssetToken is unmapped ⇒ Auction
        // records in trusted top-up mode (no ERC20 pull), which is exactly the
        // read surface the lens probes.
        vm.startPrank(OWNER);
        auction.startAuction(WETH, 100e18);
        auction.startAuction(WBTC, 50e18);
        auction.startAuction(MBRN, 7e18); // protocol denom, not in the basket
        vm.stopPrank();

        FrontendLens.LiveAuction[] memory live = lens.liveFeeAuctions();
        assertEq(live.length, 3);

        // Verify each row against a direct feeAuctions read.
        bool sawWeth;
        bool sawWbtc;
        bool sawMbrn;
        for (uint256 i = 0; i < live.length; i++) {
            (, uint256 amt, uint64 st, bool exists) = auction.feeAuctions(live[i].denom);
            assertTrue(exists);
            assertEq(live[i].amount, amt);
            assertEq(live[i].startTime, st);
            if (live[i].denom == WETH) sawWeth = true;
            if (live[i].denom == WBTC) sawWbtc = true;
            if (live[i].denom == MBRN) sawMbrn = true;
        }
        assertTrue(sawWeth && sawWbtc && sawMbrn);
    }

    function test_LiveFeeAuctions_OnlyLiveReturned() public {
        _deployMultiAsset();
        // Only WBTC has a live auction; WETH/CDT/MBRN do not.
        vm.prank(OWNER);
        auction.startAuction(WBTC, 42e18);

        FrontendLens.LiveAuction[] memory live = lens.liveFeeAuctions();
        assertEq(live.length, 1);
        assertEq(live[0].denom, WBTC);
        assertEq(live[0].amount, 42e18);
    }

    function test_LiveFeeAuctions_EmptyBasket() public {
        // No collateral assets; probing only CDT/MBRN, none started.
        Collateral.AssetParams[] memory genesis = new Collateral.AssetParams[](0);
        _deploy(genesis);

        FrontendLens.LiveAuction[] memory live = lens.liveFeeAuctions();
        assertEq(live.length, 0);
    }
}
