// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Transmuter} from "../contracts/Transmuter.sol";
import {RedemptionEngine} from "../contracts/RedemptionEngine.sol";
import {MembraneToken} from "../contracts/lib/Tokenfactory.sol";
import {
    BlacklistMembraneToken,
    BlacklistMembraneToken6,
    MembraneToken19,
    ShareRedemptionRegistryMock,
    ShareRedemptionVaultMock
} from "./TransmuterShareRedemption.t.sol";

contract RedemptionEngineNativeDecimalsTest is Test {
    address internal constant OWNER = address(0xA11CE);
    address internal constant GOV = address(0xB0B);
    address internal constant ALICE = address(0xA11);
    address internal constant RANDO = address(0xBAD);

    MembraneToken internal cdt;
    BlacklistMembraneToken6 internal usdc;
    RedemptionEngine internal engine;
    ShareRedemptionRegistryMock internal registry;
    ShareRedemptionVaultMock internal vault;
    uint256 internal closedExposure;

    function setUp() public {
        cdt = new MembraneToken("CDT", "CDT", OWNER);
        usdc = new BlacklistMembraneToken6("USD Coin", "USDC", OWNER);
        registry = new ShareRedemptionRegistryMock();
        engine = new RedemptionEngine(address(registry), address(cdt), address(usdc), address(this));
        vault = new ShareRedemptionVaultMock(IERC20(address(cdt)), IERC20(address(usdc)));
        registry.configure(address(engine), address(vault), 100e18);

        vm.startPrank(OWNER);
        cdt.grantRole(cdt.MINTER_ROLE(), OWNER);
        usdc.grantRole(usdc.MINTER_ROLE(), OWNER);
        cdt.mint(address(this), 300e18 + 3);
        usdc.mint(address(vault), 100e6);
        vm.stopPrank();
        cdt.approve(address(engine), type(uint256).max);
    }

    function recordVaultRedemption(address vault_, uint256 amount) external {
        require(msg.sender == address(engine), "only engine");
        require(vault_ == address(vault), "wrong vault");
        closedExposure += amount;
        registry.setExposure(registry.exposure() - amount);
    }

    function test_SixDecimalFullRouteConservesNativeAndCanonicalValue() public {
        uint256 cdtBefore = cdt.balanceOf(address(this));

        (uint256 pairedOut, uint256 canonicalServed, uint256 unused) = engine.routeRedemption(ALICE, 100e18, 100e6, 1);

        assertEq(pairedOut, 100e6, "paired output is native USDC");
        assertEq(canonicalServed, 100e18, "service is canonical CDT");
        assertEq(unused, 0);
        assertEq(cdt.balanceOf(address(this)), cdtBefore - 100e18);
        assertEq(cdt.balanceOf(address(vault)), 100e18);
        assertEq(usdc.balanceOf(ALICE), 100e6);
        assertEq(closedExposure, 100e18);
        assertEq(registry.exposure(), 0);
        assertEq(cdt.balanceOf(address(engine)), 0);
        assertEq(usdc.balanceOf(address(engine)), 0);
    }

    function test_SixDecimalPartialFillConsumesOnlyCanonicalValueServed() public {
        vault.setServeCap(40e6);
        uint256 cdtBefore = cdt.balanceOf(address(this));

        (uint256 pairedOut, uint256 canonicalServed, uint256 unused) = engine.routeRedemption(ALICE, 100e18, 40e6, 1);

        assertEq(pairedOut, 40e6);
        assertEq(canonicalServed, 40e18);
        assertEq(unused, 60e18);
        assertEq(cdt.balanceOf(address(this)), cdtBefore - 40e18);
        assertEq(cdt.balanceOf(address(vault)), 40e18);
        assertEq(usdc.balanceOf(ALICE), 40e6);
        assertEq(usdc.balanceOf(address(vault)), 60e6);
        assertEq(closedExposure, 40e18);
        assertEq(registry.exposure(), 60e18);
        assertEq(cdt.balanceOf(address(engine)), 0);
        assertEq(usdc.balanceOf(address(engine)), 0);
    }

    function test_SixDecimalCanonicalRemainderIsRefundedExactly() public {
        uint256 cdtBefore = cdt.balanceOf(address(this));

        (uint256 pairedOut, uint256 canonicalServed, uint256 unused) =
            engine.routeRedemption(ALICE, 100e18 + 1, 100e6, 1);

        assertEq(pairedOut, 100e6);
        assertEq(canonicalServed, 100e18);
        assertEq(unused, 1);
        assertEq(cdt.balanceOf(address(this)), cdtBefore - 100e18);
        assertEq(cdt.balanceOf(address(vault)), 100e18);
        assertEq(usdc.balanceOf(ALICE), 100e6);
        assertEq(cdt.balanceOf(address(engine)), 0);
    }

    function test_SixDecimalSubNativeRequestIsFullyRefunded() public {
        uint256 cdtBefore = cdt.balanceOf(address(this));

        (uint256 pairedOut, uint256 canonicalServed, uint256 unused) = engine.routeRedemption(ALICE, 1, 0, 1);

        assertEq(pairedOut, 0);
        assertEq(canonicalServed, 0);
        assertEq(unused, 1);
        assertEq(cdt.balanceOf(address(this)), cdtBefore);
        assertEq(cdt.balanceOf(address(vault)), 0);
        assertEq(usdc.balanceOf(ALICE), 0);
        assertEq(closedExposure, 0);
        assertEq(cdt.balanceOf(address(engine)), 0);
    }

    function test_SixDecimalMinOutFailureRollsBackAllValueAndExposure() public {
        vault.setServeCap(40e6);
        uint256 cdtBefore = cdt.balanceOf(address(this));

        vm.expectRevert(abi.encodeWithSelector(RedemptionEngine.SlippageExceeded.selector, 40e6, 41e6));
        engine.routeRedemption(ALICE, 100e18, 41e6, 1);

        assertEq(cdt.balanceOf(address(this)), cdtBefore);
        assertEq(cdt.balanceOf(address(vault)), 0);
        assertEq(usdc.balanceOf(ALICE), 0);
        assertEq(usdc.balanceOf(address(vault)), 100e6);
        assertEq(closedExposure, 0);
        assertEq(registry.exposure(), 100e18);
        assertEq(engine.cursorIndex(), 0);
    }

    function test_SixDecimalRecipientFailureRollsBackAllValueAndExposure() public {
        usdc.setBlockedRecipient(ALICE, true);
        uint256 cdtBefore = cdt.balanceOf(address(this));

        vm.expectRevert(abi.encodeWithSelector(BlacklistMembraneToken.BlockedRecipient.selector, ALICE));
        engine.routeRedemption(ALICE, 100e18, 0, 1);

        assertEq(cdt.balanceOf(address(this)), cdtBefore);
        assertEq(cdt.balanceOf(address(vault)), 0);
        assertEq(usdc.balanceOf(ALICE), 0);
        assertEq(usdc.balanceOf(address(vault)), 100e6);
        assertEq(closedExposure, 0);
        assertEq(registry.exposure(), 100e18);
        assertEq(cdt.balanceOf(address(engine)), 0);
        assertEq(usdc.balanceOf(address(engine)), 0);
    }

    function test_SixDecimalMalformedVaultSettlementRollsBack() public {
        vault.setSkipPayment(true);
        uint256 cdtBefore = cdt.balanceOf(address(this));

        vm.expectRevert(
            abi.encodeWithSelector(RedemptionEngine.InvalidPairedSettlement.selector, address(vault), 100e6, 0)
        );
        engine.routeRedemption(ALICE, 100e18, 0, 1);

        assertEq(cdt.balanceOf(address(this)), cdtBefore);
        assertEq(cdt.balanceOf(address(vault)), 0);
        assertEq(usdc.balanceOf(address(vault)), 100e6);
        assertEq(closedExposure, 0);
        assertEq(registry.exposure(), 100e18);
    }

    function test_SixDecimalExtraPairedDonationCannotInflateService() public {
        vault.setServeCap(40e6);
        vault.setExtraPairedDonation(1);

        (uint256 pairedOut, uint256 canonicalServed, uint256 unused) = engine.routeRedemption(ALICE, 100e18, 40e6, 1);

        assertEq(pairedOut, 40e6, "donation is not counted as service");
        assertEq(canonicalServed, 40e18, "donation cannot inflate canonical service");
        assertEq(unused, 60e18);
        assertEq(usdc.balanceOf(ALICE), 40e6);
        assertEq(usdc.balanceOf(address(engine)), 1, "donation cannot DoS the route");
        assertEq(closedExposure, 40e18);
        assertEq(registry.exposure(), 60e18);
    }

    function test_OnlyBoundTransmuterCanRoute() public {
        vm.prank(RANDO);
        vm.expectRevert(RedemptionEngine.NotTransmuter.selector);
        engine.routeRedemption(ALICE, 1e18, 0, 1);
    }

    function test_RealTransmuterAcceptsSixDecimalPairedAsset() public {
        Transmuter real = new Transmuter(OWNER, GOV, _cfg(), IERC20(address(cdt)), IERC20(address(usdc)));
        assertEq(real.pairedAssetDecimals(), 6);
        assertEq(real.pairedScale(), 1e12);
    }

    function test_NineteenDecimalsUsesDownscaleAndNonCanonicalCdtStillReverts() public {
        MembraneToken19 paired19 = new MembraneToken19("Pair19", "P19", OWNER);
        RedemptionEngine engine19 =
            new RedemptionEngine(address(registry), address(cdt), address(paired19), address(this));
        assertEq(engine19.servedAssetDecimals(), 19);
        assertEq(engine19.pairedScale(), 10);

        vm.expectRevert(abi.encodeWithSelector(RedemptionEngine.InvalidDecimals.selector, address(usdc), uint8(6)));
        new RedemptionEngine(address(registry), address(usdc), address(usdc), address(this));
    }

    function _cfg() internal pure returns (Transmuter.TConfig memory cfg) {
        cfg = Transmuter.TConfig({
            discounts_contract: address(0),
            cdp_contract: address(0xCDD),
            collateral_contract: address(0),
            acquisition_contract: address(0xACC),
            revenue_distributor: address(0xDDD),
            cdt_denom: bytes32("CDT"),
            paired_asset_denom: bytes32("USDC"),
            usage_fee: 0,
            affiliate_fee: 0,
            send_swap_fee: false,
            revenue_distributor_fee_percentage: 0,
            max_management_fee: 0,
            switching_period: 14 days,
            switching_execution_window: 2 days
        });
    }
}
