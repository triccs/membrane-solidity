// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {Test} from "forge-std/Test.sol";
import {CuratorVault} from "../contracts/vaults/CuratorVault.sol";
import {CuratorAllocator} from "../contracts/CuratorAllocator.sol";
import {MockToken, MockRegistry, MockDrawTracker, MockVenue} from "./CuratorVault.t.sol";
import {
    AllowAllDeploymentVaultProvenance,
    deployCuratorIncentiveFacet
} from "./mocks/MockDeploymentVaultProvenance.sol";

contract CarrySupplyChild is ERC20 {
    IERC20 public immutable underlying;
    uint8 public mode; // 0 honest, 1 revert, 2 consume stipend then revert

    constructor(IERC20 asset_, uint8 mode_) ERC20("supply-child", "SUP") {
        underlying = asset_;
        mode = mode_;
    }

    function asset() external view returns (address) { return address(underlying); }
    function setMode(uint8 nextMode) external { mode = nextMode; }
    function totalAssets() public view returns (uint256) { return underlying.balanceOf(address(this)); }
    function convertToAssets(uint256 shares) public view returns (uint256) {
        uint256 supply = totalSupply();
        return supply == 0 ? shares : shares * totalAssets() / supply;
    }
    function deposit(uint256 assets, address receiver) external returns (uint256 shares) {
        if (mode == 1) revert("supply-revert");
        if (mode == 2) {
            uint256 x;
            while (gasleft() > 300) x = uint256(keccak256(abi.encode(x)));
            revert(string(abi.encode(x)));
        }
        shares = assets;
        underlying.transferFrom(msg.sender, address(this), assets);
        _mint(receiver, shares);
    }
}

/// @notice Defensive cold-path harness for the bounded automatic supply tail.
///         It measures honest, reverting and stipend-burning children and pins
///         exact idle preservation independently of gas usage.
contract CarrySupplyGasHarnessTest is Test {
    MockToken internal cdt;
    MockToken internal usdc;
    MockRegistry internal registry;
    CuratorAllocator internal protocolAllocator;
    MockDrawTracker internal drawTracker;
    CuratorVault internal vault;
    MockVenue internal venueA;

    address internal constant OWNER = address(0xA11CE);
    address internal constant CURATOR = address(0xC0FFEE);
    address internal constant ALLOCATOR = address(0xA110C);
    address internal constant ALICE = address(0x1111);
    address internal constant REVDIST = address(0xDDDD);
    uint256 internal constant TL = 1 days;

    event SupplyGas(bytes32 indexed scenario, uint256 gasUsed, uint256 deployed, uint256 idle);

    function setUp() public {
        vm.warp(30 days);
        cdt = new MockToken("CDT", "CDT");
        usdc = new MockToken("USDC", "USDC");
        registry = new MockRegistry();
        registry.setCdt(address(cdt));
        registry.setRevenueDistributor(REVDIST);
        protocolAllocator = new CuratorAllocator(registry, address(cdt), address(usdc));
        registry.setCuratorAllocator(address(protocolAllocator));
        drawTracker = new MockDrawTracker(cdt, usdc);
        registry.setTransmuter(address(drawTracker));

        vault = new CuratorVault(
            CuratorVault.CoreParams({
                owner: OWNER,
                asset: address(usdc),
                name: "cvUSDC",
                symbol: "cvUSDC",
                cdt: address(cdt),
                registry: address(registry),
                drawTracker: address(drawTracker),
                revenueDistributor: REVDIST,
                timelock: TL,
                bufferTargetWad: 0
            }),
            address(new AllowAllDeploymentVaultProvenance()),
            deployCuratorIncentiveFacet()
        );
        venueA = new MockVenue(IERC20(address(usdc)));

        vm.startPrank(OWNER);
        vault.setCurator(CURATOR);
        vault.setIsAllocator(ALLOCATOR, true);
        vm.stopPrank();
        vm.prank(CURATOR);
        vault.acceptCurator();
    }

    function _setSupplyQueue(address[] memory queue) internal {
        vm.prank(ALLOCATOR);
        vault.setSupplyQueue(queue);
    }

    function _admitAndQueue(CarrySupplyChild first, address second) internal {
        vm.startPrank(CURATOR);
        vault.submitCap(address(first), 1_000_000e18);
        if (second != address(0)) vault.submitCap(second, 1_000_000e18);
        vm.stopPrank();
        vm.warp(block.timestamp + TL);
        vault.acceptCap(address(first));
        if (second != address(0)) vault.acceptCap(second);
        address[] memory queue = new address[](second == address(0) ? 1 : 2);
        queue[0] = address(first);
        if (second != address(0)) queue[1] = second;
        _setSupplyQueue(queue);
    }

    function _recognize(uint256 amount) internal returns (uint256 gasUsed) {
        usdc.mint(address(vault), amount);
        vm.cool(address(vault));
        vm.cool(address(usdc));
        uint256 beforeGas = gasleft();
        vm.prank(address(protocolAllocator));
        vault.allocatorRecognizeInitialCarry(ALICE, amount, 0);
        gasUsed = beforeGas - gasleft();
    }

    function test_Gas_ColdHonestSupplyChild() public {
        CarrySupplyChild child = new CarrySupplyChild(IERC20(address(usdc)), 0);
        _admitAndQueue(child, address(0));
        uint256 amount = 1_000e18;
        uint256 gasUsed = _recognize(amount);
        emit SupplyGas("honest", gasUsed, child.totalAssets(), vault.idleLedger());
        emit log_named_uint("cold honest bounded supply gas", gasUsed);
        assertEq(child.totalAssets(), amount, "honest child received exact amount");
        assertEq(vault.idleLedger(), 0, "honest supply left no idle");
    }

    function test_Gas_RevertingHeadPreservesAndReachesTail() public {
        CarrySupplyChild child = new CarrySupplyChild(IERC20(address(usdc)), 1);
        _admitAndQueue(child, address(venueA));
        uint256 amount = 1_000e18;
        uint256 gasUsed = _recognize(amount);
        emit SupplyGas("revert", gasUsed, venueA.totalAssets(), vault.idleLedger());
        emit log_named_uint("cold reverting-head supply gas", gasUsed);
        assertEq(child.totalAssets(), 0, "reverting child received nothing");
        assertEq(venueA.totalAssets(), amount, "healthy tail received exact amount");
        assertEq(vault.idleLedger(), 0, "revert did not strand idle");
    }

    function test_Gas_BurningHeadPreservesAndReachesTail() public {
        CarrySupplyChild child = new CarrySupplyChild(IERC20(address(usdc)), 2);
        _admitAndQueue(child, address(venueA));
        uint256 amount = 1_000e18;
        uint256 gasUsed = _recognize(amount);
        emit SupplyGas("burn", gasUsed, venueA.totalAssets(), vault.idleLedger());
        emit log_named_uint("cold gas-burning-head supply gas", gasUsed);
        assertEq(child.totalAssets(), 0, "burning child received nothing");
        assertEq(venueA.totalAssets(), amount, "healthy tail received exact amount");
        assertEq(vault.idleLedger(), 0, "gas burn did not strand idle");
    }

    function test_AllFailedChildrenPreserveExactIdleAndLaterIngressRetries() public {
        CarrySupplyChild reverting = new CarrySupplyChild(IERC20(address(usdc)), 1);
        CarrySupplyChild burning = new CarrySupplyChild(IERC20(address(usdc)), 2);
        _admitAndQueue(reverting, address(burning));
        uint256 amount = 1_000e18;
        _recognize(amount);

        assertEq(reverting.totalAssets(), 0, "reverting child moved no assets");
        assertEq(burning.totalAssets(), 0, "burning child moved no assets");
        assertEq(vault.idleLedger(), amount, "all-failure tail preserved exact idle");
        assertEq(usdc.balanceOf(address(vault)), amount, "idle ledger equals physical assets");

        burning.setMode(0);
        uint256 second = 100e18;
        _recognize(second);
        assertEq(burning.totalAssets(), amount + second, "later ingress retried deferred idle");
        assertEq(vault.idleLedger(), 0, "retry deployed old and new idle exactly once");
    }

    function test_PersistentCursorReachesHealthyFourthChildOnNextIngress() public {
        CarrySupplyChild[] memory children = new CarrySupplyChild[](4);
        address[] memory queue = new address[](4);
        vm.startPrank(CURATOR);
        for (uint256 i; i < 4; ++i) {
            children[i] = new CarrySupplyChild(IERC20(address(usdc)), i == 3 ? 0 : 1);
            queue[i] = address(children[i]);
            vault.submitCap(queue[i], 1_000_000e18);
        }
        vm.stopPrank();
        vm.warp(block.timestamp + TL);
        for (uint256 i; i < 4; ++i) vault.acceptCap(queue[i]);
        _setSupplyQueue(queue);

        _recognize(1_000e18);
        assertEq(vault.idleLedger(), 1_000e18, "three-attempt bound deferred exact idle");
        assertEq(children[3].totalAssets(), 0, "fourth child was outside first-call bound");

        _recognize(100e18);
        assertEq(children[3].totalAssets(), 1_100e18, "next ingress resumed at fourth child");
        assertEq(vault.idleLedger(), 0, "resumed draw cleared deferred plus new idle");
    }
}
