// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {MembraneToken} from "../contracts/lib/Tokenfactory.sol";
import {RealWiringFixture} from "./RealWiringFixture.sol";
import {CuratorAllocator} from "../contracts/CuratorAllocator.sol";
import {CuratorRegistry} from "../contracts/CuratorRegistry.sol";
import {CuratorVaultFactory} from "../contracts/CuratorVaultFactory.sol";
import {CuratorBondEscrow} from "../contracts/vaults/CuratorBondEscrow.sol";
import {CuratorVault} from "../contracts/vaults/CuratorVault.sol";
import {AllowAllDeploymentVaultProvenance, deployCuratorVaultFactory} from "./mocks/MockDeploymentVaultProvenance.sol";

contract ConfiguredDecimalPairedToken is MembraneToken {
    uint8 private immutable _nativeDecimals;

    constructor(address admin, uint8 nativeDecimals) MembraneToken("USD Coin", "USDC", admin) {
        _nativeDecimals = nativeDecimals;
    }

    function decimals() public view override returns (uint8) {
        return _nativeDecimals;
    }
}

/// @notice Real Cdp-to-Transmuter Carry and ordinary exit across paired-token precisions.
abstract contract CarryE1RealDecimalFixture is RealWiringFixture {
    address internal constant CURATOR = address(0xCA);
    uint256 internal constant BORROW = 100e18;

    CuratorRegistry internal registry;
    CuratorAllocator internal allocator;
    CuratorVaultFactory internal factory;
    CuratorVault internal vault;

    function _pairedDecimals() internal pure virtual returns (uint8);

    function _nativeUnits(uint256 canonical) internal pure returns (uint256) {
        uint8 decimals = _pairedDecimals();
        return decimals <= 18 ? canonical / (10 ** (18 - decimals)) : canonical * (10 ** (decimals - 18));
    }

    function _newPairedToken() internal override returns (MembraneToken) {
        return new ConfiguredDecimalPairedToken(OWNER, _pairedDecimals());
    }

    function setUp() public override {
        vm.warp(1 days);
        super.setUp();

        factory = deployCuratorVaultFactory(address(new AllowAllDeploymentVaultProvenance()));
        registry = new CuratorRegistry(OWNER, GOV, IERC20(address(cdt)));
        allocator = new CuratorAllocator(registry, address(cdt), address(usdc));

        vm.startPrank(OWNER);
        registry.initialize(address(revdist), address(factory), address(0), address(allocator));
        registry.setTransmuter(address(transmuter));
        registry.setServedAssetDenom(bytes32("USDC"));
        transmuter.setCuratorRegistry(address(registry));
        cdp.setCuratorAllocator(address(allocator));
        allocator.setCdp(address(cdp));
        vm.stopPrank();

        vault = CuratorVault(
            payable(factory.createCuratorVault(
                    CuratorVault.CoreParams({
                        owner: OWNER,
                        asset: address(usdc),
                        name: "E1 Real Decimal Vault",
                        symbol: "e1rdv",
                        cdt: address(cdt),
                        registry: address(registry),
                        drawTracker: address(transmuter),
                        revenueDistributor: address(revdist),
                        timelock: 1 days,
                        bufferTargetWad: 0
                    }),
                    bytes32("e1-real-decimal")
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
        uint256 bond = escrow.requiredBondForAum(BORROW);
        uint256 bridge = escrow.requiredBridgeForAum(BORROW);
        vm.prank(OWNER);
        usdc.mint(CURATOR, bond + bridge);
        vm.startPrank(CURATOR);
        usdc.approve(address(escrow), bond + bridge);
        escrow.contribute(bond);
        escrow.contributeBridge(bridge);
        vm.stopPrank();

        // Paired funds are native units; Transmuter tranche stake is canonical.
        vm.prank(OWNER);
        usdc.mint(BOB, _nativeUnits(2 * BORROW));
        vm.startPrank(BOB);
        usdc.approve(address(transmuter), _nativeUnits(2 * BORROW));
        bytes32[] memory assets = new bytes32[](1);
        bool[] memory juniors = new bool[](1);
        uint256[] memory amounts = new uint256[](1);
        assets[0] = WETH;
        juniors[0] = false;
        amounts[0] = 2 * BORROW;
        transmuter.enterVault(BOB, 0, _nativeUnits(2 * BORROW), assets, juniors, amounts, bytes32(0));
        vm.stopPrank();
        assertEq(usdc.balanceOf(address(transmuter)), _nativeUnits(2 * BORROW), "native paired inventory seeded");
        assertEq(transmuter.cumulativePairedDeposited(), _nativeUnits(2 * BORROW), "native paired deposit tracked");
        assertEq(transmuter.pairedSideTotal(), 2 * BORROW, "paired side uses canonical units");
        assertEq(_trancheStaked(WETH, false), 2 * BORROW, "senior stake uses canonical units");
    }

    function test_RealDecimalDrawAndQuarterExitLeavesE1ExposureLive() public {
        assertEq(usdc.decimals(), _pairedDecimals(), "paired token uses configured decimals");
        assertEq(transmuter.pairedAssetDecimals(), _pairedDecimals(), "real Transmuter uses configured decimals");
        assertEq(allocator.pairedAssetDecimals(), _pairedDecimals(), "real Allocator uses configured decimals");

        vm.prank(ALICE);
        uint256 pid = cdp.deposit(0, ALICE, _funds(WETH, 1000e18));
        uint256 pairedBefore = usdc.balanceOf(address(vault));

        vm.prank(ALICE);
        uint256 shares = cdp.increaseDebtAndCarry(pid, WETH, BORROW, address(vault));

        assertGt(shares, 0, "real Carry minted borrower shares");
        assertEq(cdp.positionDebt(pid), BORROW, "real Cdp debt is canonical");
        assertEq(allocator.boundPositionOf(ALICE, address(vault)), pid, "real position bound");
        assertEq(vault.balanceOf(ALICE), shares, "borrower owns Carry shares");
        assertEq(allocator.principalOf(ALICE, address(vault)), BORROW, "principal is canonical");
        assertEq(registry.trackedAum(address(vault)), BORROW, "AUM is canonical");
        assertEq(transmuter.drawnOf(address(vault)), BORROW, "draw is canonical");
        assertEq(transmuter.liveVaultExposure(address(vault)), BORROW, "exposure is canonical");
        assertEq(
            usdc.balanceOf(address(vault)) - pairedBefore, _nativeUnits(BORROW), "paired delivery uses native units"
        );
        assertEq(usdc.balanceOf(address(transmuter)), _nativeUnits(BORROW), "paired inventory debited in native units");
        assertEq(vault.idleLedger(), _nativeUnits(BORROW), "idle ledger uses native units");

        uint256 pairedBeforeExit = usdc.balanceOf(ALICE);
        vm.prank(ALICE);
        uint256 paid = vault.redeem(shares / 4, ALICE, ALICE);

        assertEq(paid, _nativeUnits(BORROW / 4), "quarter redemption returns native units");
        assertEq(
            usdc.balanceOf(ALICE) - pairedBeforeExit, _nativeUnits(BORROW / 4), "borrower received native paired units"
        );
        assertEq(vault.idleLedger(), _nativeUnits(3 * BORROW / 4), "quarter redemption debits native idle");
        assertEq(allocator.principalOf(ALICE, address(vault)), 75e18, "canonical principal reduced");
        assertEq(registry.trackedAum(address(vault)), 75e18, "canonical AUM reduced");
        assertEq(cdp.positionDebt(pid), BORROW, "ordinary exit leaves debt live");
        assertEq(transmuter.liveVaultExposure(address(vault)), BORROW, "current E1 gap leaves exposure live");
    }

    function test_OneCanonicalWeiPrecisionBoundary() public {
        CuratorBondEscrow escrow = CuratorBondEscrow(factory.bondEscrowOf(address(vault)));
        uint256 nextBond = escrow.requiredBondForAum(BORROW + 1);
        uint256 nextBridge = escrow.requiredBridgeForAum(BORROW + 1);
        uint256 bondTopUp = nextBond > escrow.totalBonded() ? nextBond - escrow.totalBonded() : 0;
        uint256 bridgeTopUp = nextBridge > escrow.bridgeAvailable() ? nextBridge - escrow.bridgeAvailable() : 0;
        if (bondTopUp + bridgeTopUp != 0) {
            vm.prank(OWNER);
            usdc.mint(CURATOR, bondTopUp + bridgeTopUp);
            vm.startPrank(CURATOR);
            usdc.approve(address(escrow), bondTopUp + bridgeTopUp);
            if (bondTopUp != 0) escrow.contribute(bondTopUp);
            if (bridgeTopUp != 0) escrow.contributeBridge(bridgeTopUp);
            vm.stopPrank();
        }

        vm.prank(ALICE);
        uint256 pid = cdp.deposit(0, ALICE, _funds(WETH, 1000e18));
        vm.prank(ALICE);
        uint256 shares = cdp.increaseDebtAndCarry(pid, WETH, BORROW + 1, address(vault));
        uint256 converted = _pairedDecimals() < 18 ? BORROW : BORROW + 1;
        uint256 retained = BORROW + 1 - converted;
        assertGt(shares, 0, "precision-boundary draw mints shares");
        assertEq(cdp.positionDebt(pid), BORROW + 1, "debt preserves canonical wei");
        assertEq(allocator.principalOf(ALICE, address(vault)), BORROW + 1, "principal preserves canonical wei");
        assertEq(transmuter.liveVaultExposure(address(vault)), converted, "exposure covers only converted CDT");
        assertEq(vault.idleLedger(), _nativeUnits(converted), "paired output preserves native units");
        assertEq(vault.bufferBalance(), retained, "unconvertible canonical remainder stays as CDT");
    }
}

contract CarryE1RealSixDecimalTest is CarryE1RealDecimalFixture {
    function _pairedDecimals() internal pure override returns (uint8) {
        return 6;
    }
}

contract CarryE1RealZeroDecimalTest is CarryE1RealDecimalFixture {
    function _pairedDecimals() internal pure override returns (uint8) {
        return 0;
    }
}

contract CarryE1RealTwelveDecimalTest is CarryE1RealDecimalFixture {
    function _pairedDecimals() internal pure override returns (uint8) {
        return 12;
    }
}

contract CarryE1RealTwentyFourDecimalTest is CarryE1RealDecimalFixture {
    function _pairedDecimals() internal pure override returns (uint8) {
        return 24;
    }
}

contract CarryE1RealThirtySixDecimalTest is CarryE1RealDecimalFixture {
    function _pairedDecimals() internal pure override returns (uint8) {
        return 36;
    }
}
