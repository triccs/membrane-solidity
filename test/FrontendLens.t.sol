// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {FrontendLens} from "../contracts/lens/FrontendLens.sol";
import {Collateral} from "../contracts/Collateral.sol";
import {Auction} from "../contracts/Auction.sol";
import {MembraneToken} from "../contracts/lib/Tokenfactory.sol";
import {LtvDisco} from "../contracts/LtvDisco.sol";
import {PointsSystem} from "../contracts/PointsSystem.sol";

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

/// @title  LensDiscoPoints
/// @notice Points stand-in for `previewClaimRevenue` exactness tests. The lens
///         reads `sacrificeRatioWad(user,class)` via a HARD view call; the real
///         claim also fires the best-effort award hooks (no-ops here so they
///         never revert). Mirrors `MockDiscoPoints` in test/LtvDisco.t.sol.
contract LensDiscoPoints {
    mapping(address => mapping(PointsSystem.Class => uint256)) public sacrificeRatioWad;

    function setSacrifice(address user, PointsSystem.Class class_, uint256 r) external {
        sacrificeRatioWad[user][class_] = r;
    }

    function awardLenderRevenue(address, uint256) external {}
    function awardAffiliateFee(address, uint256, PointsSystem.Class) external {}
}

/// @title  FrontendLensClaimPreviewTest
/// @notice GAP 1 — `previewClaimRevenue` is a byte-faithful dry-run of the real
///         `LtvDisco.claimRevenueForUser`. The decisive assertions stand up a
///         real LtvDisco + points, accrue revenue, set affiliate/depositor
///         fee-sacrifice ratios, PREVIEW, then execute the REAL claim and assert
///         every returned component equals the actual transfer / pool delta to
///         the wei (rich scenario + the r=0 identity path).
contract FrontendLensClaimPreviewTest is Test {
    FrontendLens internal lens;
    LtvDisco internal disco;
    LensDiscoPoints internal points;
    MembraneToken internal mbrn;
    MembraneToken internal cdt;

    address internal constant OWNER = address(0xA11CE);
    address internal constant GOV = address(0xB0B);
    address internal constant ALICE = address(0xA1);
    address internal constant MANAGER = address(0xCAFE);
    address internal constant AFF = address(0xA5501);
    address internal constant REVDIST = address(0xDEC);

    bytes32 internal constant ATOM = bytes32("uatom");

    function setUp() public {
        mbrn = new MembraneToken("MBRN", "MBRN", OWNER);
        cdt = new MembraneToken("CDT", "CDT", OWNER);
        points = new LensDiscoPoints();

        LtvDisco.Config memory cfg = LtvDisco.Config({
            minimumDeposit: 1e18,
            unstakingPeriod: 14 days,
            unstakeExecutionWindow: 2 days,
            ltvSwitchingPeriod: 14 days,
            ltvSwitchingExecutionWindow: 2 days,
            managerFeeChangePeriod: 14 days,
            managerFeeChangeExecutionWindow: 2 days,
            affiliateFee: 1e16, // 1%
            maxManagementFee: 25e16
        });
        disco = new LtvDisco(OWNER, GOV, IERC20(address(mbrn)), IERC20(address(cdt)), cfg);

        vm.startPrank(OWNER);
        address[] memory emptyQuotes;
        disco.initialize(
            address(0), // acquisition (unused on the claim path)
            address(0), // auction
            address(0), // cdp
            address(0), // collateralStream1
            address(0), // emissionsVoting
            address(0), // liquidationEngine
            address(0), // oracleStream1
            address(points), // pointsSystem — WIRED
            emptyQuotes,
            REVDIST, // revenueDistributor
            address(0),
            address(0)
        );

        bytes32 minter = mbrn.MINTER_ROLE();
        mbrn.grantRole(minter, OWNER);
        mbrn.mint(ALICE, 1_000_000e18);

        bytes32 cdtMinter = cdt.MINTER_ROLE();
        cdt.grantRole(cdtMinter, OWNER);
        cdt.mint(REVDIST, 1_000_000e18);
        vm.stopPrank();

        vm.prank(ALICE);
        mbrn.approve(address(disco), type(uint256).max);
        vm.prank(REVDIST);
        cdt.approve(address(disco), type(uint256).max);

        // The claim/redeem previews take their target as a parameter, so the
        // lens's collateral/cdp/auction immutables are irrelevant here.
        lens = new FrontendLens(address(0), address(0), address(0));
    }

    /// @notice Rich scenario: affiliate 50% sacrifice, depositor 20% — preview
    ///         matches the real claim's transfers + pool delta to the wei, and
    ///         satisfies the conservation identity.
    function test_previewClaimRevenue_matchesRealClaim_allSacrifices() public {
        vm.prank(ALICE);
        disco.submitDeposit(ATOM, 90, 100e18, address(0), address(0));
        vm.prank(ALICE);
        disco.setAffiliate(ALICE, AFF, bytes32("ref"));

        points.setSacrifice(AFF, PointsSystem.Class.Lender, 5e17); // 50%
        points.setSacrifice(ALICE, PointsSystem.Class.Lender, 2e17); // 20%

        vm.prank(REVDIST);
        disco.addRevenue(ATOM, 10e18);

        (uint256 grossShare, uint256 affFees, uint256 userPayout, uint256 sacrificed) =
            lens.previewClaimRevenue(address(disco), ALICE, ATOM);

        // Conservation: every wei of the gross share is paid or sacrificed.
        assertEq(grossShare, affFees + userPayout + sacrificed, "conservation identity");
        assertEq(grossShare, 10e18, "grossShare == full pool for the sole depositor");

        // Hand-computed pins.
        assertEq(affFees, 5e16, "aff: 0.1 cut - 0.05 sacrifice = 0.05");
        assertEq(userPayout, 792e16, "user: residual 9.9 - 20% = 7.92");
        assertEq(sacrificed, 203e16, "sacrificed: 0.05 + 1.98 = 2.03");

        // Now execute the REAL claim and match every component to the wei.
        uint256 affBefore = cdt.balanceOf(AFF);
        uint256 aliceBefore = cdt.balanceOf(ALICE);
        uint256 poolBefore = disco.revenuePoolOf(ATOM);

        disco.claimRevenueForUser(ALICE, ATOM);

        assertEq(cdt.balanceOf(AFF) - affBefore, affFees, "affiliate transfer == affiliateFees");
        assertEq(cdt.balanceOf(ALICE) - aliceBefore, userPayout, "user transfer == userPayout");
        assertEq(disco.revenuePoolOf(ATOM) - poolBefore, sacrificed, "pool delta == sacrificedTotal");
    }

    /// @notice r = 0 everywhere: full payouts, nothing sacrificed — preview is
    ///         byte-identical to the legacy claim.
    function test_previewClaimRevenue_zeroSacrifice_matchesRealClaim() public {
        vm.prank(ALICE);
        disco.submitDeposit(ATOM, 90, 100e18, address(0), address(0));
        vm.prank(ALICE);
        disco.setAffiliate(ALICE, AFF, bytes32("ref"));

        vm.prank(REVDIST);
        disco.addRevenue(ATOM, 10e18);

        (uint256 grossShare, uint256 affFees, uint256 userPayout, uint256 sacrificed) =
            lens.previewClaimRevenue(address(disco), ALICE, ATOM);

        assertEq(grossShare, 10e18);
        assertEq(affFees, 1e17, "full affiliate cut");
        assertEq(userPayout, 99e17, "full residual 10 - 0.1");
        assertEq(sacrificed, 0, "nothing sacrificed at r=0");

        uint256 affBefore = cdt.balanceOf(AFF);
        uint256 aliceBefore = cdt.balanceOf(ALICE);
        uint256 poolBefore = disco.revenuePoolOf(ATOM);

        disco.claimRevenueForUser(ALICE, ATOM);

        assertEq(cdt.balanceOf(AFF) - affBefore, affFees);
        assertEq(cdt.balanceOf(ALICE) - aliceBefore, userPayout);
        assertEq(disco.revenuePoolOf(ATOM) - poolBefore, sacrificed);
    }

    /// @notice R77: with several affiliates added at different times the
    ///         preview equals the real claim, in the first period and in the
    ///         next one (where only the newest affiliate is paid).
    function test_previewClaimRevenue_R77_timeWeightedAffiliates_matchesRealClaim() public {
        address a2 = address(0xAFF2);
        uint256 t0 = 2_000_000_000;
        vm.warp(t0);
        vm.prank(ALICE);
        disco.submitDeposit(ATOM, 90, 100e18, address(0), address(0));
        vm.prank(ALICE);
        disco.setAffiliate(ALICE, AFF, bytes32("first"));
        vm.warp(t0 + 300 days);
        vm.prank(ALICE);
        disco.setAffiliate(ALICE, a2, bytes32("second"));

        for (uint256 period = 1; period <= 2; ++period) {
            vm.warp(t0 + 300 days + period * 100 days);
            vm.prank(REVDIST);
            disco.addRevenue(ATOM, 400e18);

            (uint256 grossShare, uint256 affFees, uint256 userPayout, uint256 sacrificed) =
                lens.previewClaimRevenue(address(disco), ALICE, ATOM);
            assertEq(grossShare, 400e18, "gross share");
            assertEq(sacrificed, 0, "nothing sacrificed at r=0");

            uint256 affBefore = cdt.balanceOf(AFF);
            uint256 a2Before = cdt.balanceOf(a2);
            uint256 aliceBefore = cdt.balanceOf(ALICE);
            disco.claimRevenueForUser(ALICE, ATOM);
            uint256 affGot = cdt.balanceOf(AFF) - affBefore;
            uint256 a2Got = cdt.balanceOf(a2) - a2Before;

            assertEq(affGot + a2Got, affFees, "affiliate transfers == previewed affiliateFees");
            assertEq(cdt.balanceOf(ALICE) - aliceBefore, userPayout, "user transfer == previewed userPayout");
            if (period == 1) {
                assertEq(affGot, 3e18, "period 1: first affiliate, 300 of 400 days of the 4e18 pool");
                assertEq(a2Got, 1e18, "period 1: second affiliate, 100 of 400 days");
            } else {
                assertEq(affGot, 0, "period 2: the replaced affiliate earns nothing");
                assertEq(a2Got, 4e18, "period 2: the newest affiliate takes the pool");
            }
        }
    }

    /// @notice No deposit ⇒ all-zeros (STEP 1 early-out).
    function test_previewClaimRevenue_noDeposit_returnsZeros() public view {
        (uint256 g, uint256 a, uint256 u, uint256 s) =
            lens.previewClaimRevenue(address(disco), ALICE, ATOM);
        assertEq(g, 0);
        assertEq(a, 0);
        assertEq(u, 0);
        assertEq(s, 0);
    }
}
