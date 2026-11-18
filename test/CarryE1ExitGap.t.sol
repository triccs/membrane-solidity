// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {CuratorAllocator} from "../contracts/CuratorAllocator.sol";
import {CuratorRegistry} from "../contracts/CuratorRegistry.sol";
import {CuratorVaultFactory} from "../contracts/CuratorVaultFactory.sol";
import {Transmuter} from "../contracts/Transmuter.sol";
import {CuratorBondEscrow} from "../contracts/vaults/CuratorBondEscrow.sol";
import {CuratorVault} from "../contracts/vaults/CuratorVault.sol";
import {AllowAllDeploymentVaultProvenance, deployCuratorVaultFactory} from "./mocks/MockDeploymentVaultProvenance.sol";
import {RecallToken, RecallCdpSource} from "./CuratorRecallRetirement.t.sol";

/// @notice Characterizes the vault-level ordinary-exit accounting gap relevant to E1.
/// @dev The Cdp authority is a fixture seam, and the draw is not the production
///      Cdp fresh-mint route. This does not prove a full borrower Carry lifecycle.
contract CarryE1ExitGapTest is Test {
    address internal constant OWNER = address(0xA11CE);
    address internal constant GOVERNANCE = address(0xBEEF);
    address internal constant CURATOR = address(0xCA);
    address internal constant BORROWER = address(0xA11);

    RecallToken internal cdt;
    RecallToken internal paired;
    CuratorRegistry internal registry;
    CuratorAllocator internal allocator;
    CuratorVaultFactory internal factory;
    Transmuter internal transmuter;
    CuratorVault internal vault;

    function setUp() public {
        vm.warp(1 days);
        cdt = new RecallToken("Credit", "CDT", 18);
        paired = new RecallToken("Paired", "PAIR", 6);
        factory = deployCuratorVaultFactory(address(new AllowAllDeploymentVaultProvenance()));
        registry = new CuratorRegistry(OWNER, GOVERNANCE, IERC20(address(cdt)));
        allocator = new CuratorAllocator(registry, address(cdt), address(paired));
        RecallCdpSource cdp = new RecallCdpSource(address(allocator), address(this));
        transmuter = new Transmuter(
            OWNER,
            GOVERNANCE,
            Transmuter.TConfig({
                discounts_contract: address(0),
                cdp_contract: address(cdp),
                collateral_contract: address(0),
                acquisition_contract: address(0),
                revenue_distributor: address(0xD157),
                cdt_denom: bytes32("CDT"),
                paired_asset_denom: bytes32("PAIR"),
                usage_fee: 0,
                affiliate_fee: 0,
                send_swap_fee: false,
                revenue_distributor_fee_percentage: 0,
                max_management_fee: 0,
                switching_period: 14 days,
                switching_execution_window: 2 days
            }),
            IERC20(address(cdt)),
            IERC20(address(paired))
        );

        vm.startPrank(OWNER);
        registry.initialize(address(this), address(factory), address(0), address(allocator));
        registry.setTransmuter(address(transmuter));
        allocator.setCdp(address(cdp));
        transmuter.setCuratorRegistry(address(registry));
        vm.stopPrank();

        vault = CuratorVault(
            payable(factory.createCuratorVault(
                    CuratorVault.CoreParams({
                        owner: OWNER,
                        asset: address(paired),
                        name: "E1 Gap Vault",
                        symbol: "e1cv",
                        cdt: address(cdt),
                        registry: address(registry),
                        drawTracker: address(transmuter),
                        revenueDistributor: address(this),
                        timelock: 1 days,
                        bufferTargetWad: 0
                    }),
                    bytes32("e1-exit-gap")
                ))
        );
        vm.startPrank(OWNER);
        vault.setCdpContract(address(cdp));
        vault.setCurator(CURATOR);
        vm.stopPrank();
        vm.prank(CURATOR);
        vault.acceptCurator();
        vm.prank(OWNER);
        vault.renounceOwnership();
        registry.list(address(vault));

        CuratorBondEscrow escrow = CuratorBondEscrow(factory.bondEscrowOf(address(vault)));
        uint256 bond = escrow.requiredBondForAum(100e18);
        uint256 bridge = escrow.requiredBridgeForAum(100e18);
        paired.mint(CURATOR, bond + bridge);
        vm.startPrank(CURATOR);
        paired.approve(address(escrow), bond + bridge);
        escrow.contribute(bond);
        escrow.contributeBridge(bridge);
        vm.stopPrank();
    }

    function test_OrdinaryExitDebitsPrincipalButLeavesLiveExposure() public {
        paired.mint(BORROWER, 100e6);
        vm.startPrank(BORROWER);
        paired.approve(address(allocator), 100e6);
        allocator.allocate(1, address(vault), 100e6);
        vm.stopPrank();

        // The allocator binding and draw both execute in production contracts,
        // but the mock Cdp proves no debt and this draw is not fresh-mint Carry.
        // No dormant E1 ledger is manually written.
        assertEq(allocator.boundPositionOf(BORROWER, address(vault)), 1, "position bound to this vault");
        cdt.mint(address(vault), 40e18);
        paired.mint(address(transmuter), 40e6);
        uint256 vaultPairedBeforeDraw = paired.balanceOf(address(vault));
        vm.prank(address(vault));
        cdt.approve(address(transmuter), 40e18);
        vm.prank(address(vault));
        transmuter.drawForVault(40e18);
        assertEq(paired.balanceOf(address(vault)) - vaultPairedBeforeDraw, 40e6, "real paired draw received");

        uint256 sharesBefore = vault.balanceOf(BORROWER);
        uint256 principalBefore = allocator.principalOf(BORROWER, address(vault));
        uint256 exposureBefore = transmuter.liveVaultExposure(address(vault));
        assertEq(principalBefore, 100e18);
        assertEq(exposureBefore, 40e18);

        uint256 borrowerPairedBeforeExit = paired.balanceOf(BORROWER);
        vm.prank(BORROWER);
        vault.redeem(sharesBefore / 4, BORROWER, BORROWER);
        // The original deposit can fund this payment; it does not prove that
        // the drawn paired assets are applied to the exit.
        assertGt(paired.balanceOf(BORROWER), borrowerPairedBeforeExit, "user receives paired exit");

        assertEq(vault.balanceOf(BORROWER), sharesBefore - sharesBefore / 4, "CV shares burn");
        assertEq(allocator.shareOf(BORROWER, address(vault)), sharesBefore - sharesBefore / 4, "allocator shares burn");
        assertEq(allocator.principalOf(BORROWER, address(vault)), principalBefore * 3 / 4, "principal debits");
        assertEq(registry.trackedAum(address(vault)), principalBefore * 3 / 4, "AUM follows principal");
        // E1 production cutover must settle this borrower-exit exposure against
        // the position-carry ledger. Today ordinary exits leave it outstanding.
        assertEq(transmuter.liveVaultExposure(address(vault)), exposureBefore, "known E1 exit gap");
        assertEq(registry.redemptionExposure(address(vault)), exposureBefore, "redemption weight remains live");
    }
}
