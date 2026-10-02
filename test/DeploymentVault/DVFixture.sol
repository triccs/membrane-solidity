// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";

import {MembraneToken} from "../../contracts/lib/Tokenfactory.sol";
import {Transmuter} from "../../contracts/Transmuter.sol";
import {DeploymentVaultBase} from "../../contracts/vaults/DeploymentVaultBase.sol";
import {DeploymentVault4626} from "../../contracts/vaults/DeploymentVault4626.sol";
import {
    DeploymentVaultFactory,
    IVaultInit
} from "../../contracts/vaults/DeploymentVaultFactory.sol";
import {IDeploymentVault} from "../../contracts/interfaces/IDeploymentVault.sol";
import {MockExternalVenue} from "./MockExternalVenue.sol";
import {MockCollateral} from "../Transmuter.t.sol";

/// @notice Shared fixture for the DeploymentVault battery: real Transmuter
///         (USDC-vault conversion path), real factory + 4626 variant over
///         the configurable-malice mock venue. LE is an EOA-pranked
///         address for unit tests; the real-LE e2e lives in
///         LEIntegration.t.sol.
contract DVFixture is Test {
    MembraneToken internal cdt;
    MembraneToken internal usdc;
    Transmuter internal transmuter;
    MockCollateral internal collateral;
    DeploymentVaultFactory internal factory;
    DeploymentVault4626 internal impl4626;

    MockExternalVenue internal venueUsdc; // underlying = USDC
    MockExternalVenue internal venueCdt; // underlying = CDT
    DeploymentVault4626 internal vaultUsdc;
    DeploymentVault4626 internal vaultCdt;

    address internal constant OWNER = address(0xA11CE);
    address internal constant GOV = address(0xB0B);
    address internal constant LE = address(0x1E1E);
    address internal constant CDP = address(0xCDD);
    address internal constant ROUTER = address(0x50aa); // stub; swap tests mock it
    address internal constant CREATOR = address(0xC0DE);
    address internal constant ALICE = address(0x1111);
    address internal constant BOB = address(0x2222);
    address internal constant KEEPER = address(0x3333);

    bytes32 internal constant ASSET = bytes32("eth");

    function setUp() public virtual {
        vm.warp(30 days);
        cdt = new MembraneToken("CDT", "CDT", OWNER);
        usdc = new MembraneToken("USDC", "USDC", OWNER);
        collateral = new MockCollateral();

        transmuter = new Transmuter(
            OWNER,
            GOV,
            Transmuter.TConfig({
                discounts_contract: address(0),
                cdp_contract: CDP,
                collateral_contract: address(collateral),
                acquisition_contract: address(0),
                revenue_distributor: address(0xDDD),
                cdt_denom: bytes32("CDT"),
                paired_asset_denom: bytes32("USDC"),
                usage_fee: 1e16, // 1%
                affiliate_fee: 0,
                send_swap_fee: false,
                revenue_distributor_fee_percentage: 1e17,
                max_management_fee: 1e17,
                switching_period: 14 days,
                switching_execution_window: 2 days
            }),
            IERC20(address(cdt)),
            IERC20(address(usdc))
        );

        factory = new DeploymentVaultFactory(
            OWNER, GOV, address(cdt), address(usdc), address(transmuter), LE, CDP, ROUTER
        );
        impl4626 = new DeploymentVault4626();
        vm.prank(OWNER);
        factory.registerImplementation(bytes32("erc4626"), address(impl4626));

        venueUsdc = new MockExternalVenue(IERC20(address(usdc)));
        venueCdt = new MockExternalVenue(IERC20(address(cdt)));

        // Fund actors.
        vm.startPrank(OWNER);
        cdt.grantRole(cdt.MINTER_ROLE(), OWNER);
        usdc.grantRole(usdc.MINTER_ROLE(), OWNER);
        cdt.grantRole(cdt.BURNER_ROLE(), address(transmuter));
        usdc.grantRole(usdc.BURNER_ROLE(), address(transmuter));
        address[6] memory whom = [CREATOR, ALICE, BOB, KEEPER, LE, CDP];
        for (uint256 i = 0; i < whom.length; i++) {
            cdt.mint(whom[i], 10_000_000e18);
            usdc.mint(whom[i], 10_000_000e18);
        }
        vm.stopPrank();

        vaultUsdc = DeploymentVault4626(_createVault(address(usdc), address(venueUsdc), "dvUSDC"));
        vaultCdt = DeploymentVault4626(_createVault(address(cdt), address(venueCdt), "dvCDT"));
    }

    function _createVault(address token, address venue, string memory name_)
        internal
        returns (address vault)
    {
        vm.startPrank(CREATOR);
        MembraneToken(token).approve(address(factory), type(uint256).max);
        vault = factory.createVault(
            bytes32("erc4626"), token, name_, name_, abi.encode(venue), 10_000e18
        );
        vm.stopPrank();
    }

    /// @dev Directly initialized mutable instance for unit-testing the admin
    ///      lifecycle. Protocol-admitted factory instances are ownerless and
    ///      upgrade-frozen before `isFactoryVault` is set.
    function _createMutableVault(address token, address venue, string memory name_)
        internal
        returns (DeploymentVault4626 vault)
    {
        vault = DeploymentVault4626(
            _createMutableVaultInstance(address(impl4626), token, name_, abi.encode(venue))
        );
    }

    function _createMutableVaultInstance(
        address implementation,
        address token,
        string memory name_,
        bytes memory venueData
    ) internal returns (address vault) {
        DeploymentVaultBase.CoreParams memory p = DeploymentVaultBase.CoreParams({
            owner: CREATOR,
            asset: token,
            name: name_,
            symbol: name_,
            cdt: address(cdt),
            transmuter: token == address(cdt) ? address(0) : address(transmuter),
            liquidationEngine: LE,
            cdpContract: CDP,
            sellWallRouter: ROUTER
        });
        vault = address(
            new ERC1967Proxy(
                implementation, abi.encodeCall(IVaultInit.initialize, (p, venueData))
            )
        );
    }

    // --- helpers ---

    function _deposit(DeploymentVaultBase vault, address user, uint256 amount)
        internal
        returns (uint256 shares)
    {
        MembraneToken token = MembraneToken(vault.asset());
        vm.startPrank(user);
        token.approve(address(vault), amount);
        shares = vault.deposit(amount, user);
        vm.stopPrank();
    }

    /// @dev Seed the Transmuter with free CDT swap liquidity (a tranche
    ///      deposit — tranche capital IS the swap inventory post-P-19).
    function _seedTransmuterCdt(uint256 amount) internal {
        bytes32[] memory a = new bytes32[](1);
        bool[] memory j = new bool[](1);
        uint256[] memory v = new uint256[](1);
        a[0] = ASSET;
        j[0] = false;
        v[0] = amount;
        vm.startPrank(BOB);
        cdt.approve(address(transmuter), amount);
        transmuter.enterVault(BOB, amount, 0, a, j, v, bytes32(0));
        vm.stopPrank();
    }
}
