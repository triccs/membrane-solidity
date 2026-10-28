// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {MembraneToken} from "../../contracts/lib/Tokenfactory.sol";
import {DeploymentVault4626} from "../../contracts/vaults/DeploymentVault4626.sol";
import {IDeploymentVault} from "../../contracts/interfaces/IDeploymentVault.sol";
import {DVFixture} from "./DVFixture.sol";

/// @dev DeploymentVault4626 whose venue "claims" its whole balance of one
///      reward token. The reward address is an immutable, so the factory's
///      clones (which run this implementation's code) see it.
contract RewardDV is DeploymentVault4626 {
    address internal immutable REWARD;

    constructor(address reward) {
        REWARD = reward;
    }

    function _claimRewards() internal view override returns (address[] memory tokens, uint256[] memory amounts) {
        tokens = new address[](1);
        amounts = new uint256[](1);
        tokens[0] = REWARD;
        amounts[0] = IERC20(REWARD).balanceOf(address(this));
    }
}

/// @dev Router stand-in etched at the fixture's ROUTER address. Oracle value
///      is 1 reward = 1 CDT; the pool fills `FILL_BPS` of it (a sandwich lowers
///      the fill). Like the real router, it enforces the caller's minCdtOut.
contract MockRewardRouter {
    IERC20 internal immutable CDT;
    uint256 internal immutable FILL_BPS;

    constructor(IERC20 cdt_, uint256 fillBps) {
        CDT = cdt_;
        FILL_BPS = fillBps;
    }

    function expectedCdtFor(address, uint256 amountIn) external pure returns (uint256) {
        return amountIn;
    }

    function sellToCdtFrom(address tokenIn, uint256 amountIn, uint256 minCdtOut) external returns (uint256 out) {
        IERC20(tokenIn).transferFrom(msg.sender, address(this), amountIn);
        out = amountIn * FILL_BPS / 10_000;
        require(out >= minCdtOut, "slippage");
        CDT.transfer(msg.sender, out);
    }
}

/// @title compoundRewards sells rewards through the pull-based router path
///        with a 2% oracle floor (owner ruling 2026-10-28).
/// @notice Attacker direction: a keeper wants the reward sale to fill FAR
///         below oracle value (sandwich), extracting the difference; the vault
///         wants fill ≥ 98% of oracle or no sale.
contract CompoundRewardsTest is DVFixture {
    MembraneToken internal reward;
    RewardDV internal vault;

    function setUp() public override {
        super.setUp();
        reward = new MembraneToken("RWD", "RWD", OWNER);
        vm.startPrank(OWNER);
        reward.grantRole(reward.MINTER_ROLE(), OWNER);
        factory.registerImplementation(bytes32("rewards"), address(new RewardDV(address(reward))));
        vm.stopPrank();
        vm.startPrank(CREATOR);
        cdt.approve(address(factory), type(uint256).max);
        vault = RewardDV(
            factory.createVault(bytes32("rewards"), address(cdt), "dvR", "dvR", abi.encode(address(venueCdt)), 10_000e18)
        );
        vm.stopPrank();
    }

    function _etchRouter(uint256 fillBps) internal {
        vm.etch(ROUTER, address(new MockRewardRouter(IERC20(address(cdt)), fillBps)).code);
        vm.prank(OWNER);
        cdt.mint(ROUTER, 1_000_000e18);
    }

    function test_compoundRewards_sellsRewardAtFloorAndCredits() public {
        _etchRouter(9_950); // honest pool: 0.5% below oracle
        vm.prank(OWNER);
        reward.mint(address(vault), 1_000e18);
        uint256 routerCdtBefore = cdt.balanceOf(ROUTER);

        vm.expectEmit(true, false, false, true, address(vault));
        emit IDeploymentVault.RewardsCompounded(KEEPER, 995e18);
        vm.prank(KEEPER);
        vault.compoundRewards();

        assertEq(reward.balanceOf(address(vault)), 0, "reward sold");
        assertEq(routerCdtBefore - cdt.balanceOf(ROUTER), 995e18, "CDT delivered to the vault");
        assertEq(reward.allowance(address(vault), ROUTER), 0, "approval reset");
    }

    function test_compoundRewards_sandwichedSaleIsRefused() public {
        _etchRouter(9_000); // sandwiched: 10% below oracle, under the 2% floor
        vm.prank(OWNER);
        reward.mint(address(vault), 1_000e18);
        uint256 routerCdtBefore = cdt.balanceOf(ROUTER);

        vm.prank(KEEPER);
        vault.compoundRewards();

        assertEq(reward.balanceOf(address(vault)), 1_000e18, "reward kept for a later crank");
        assertEq(cdt.balanceOf(ROUTER), routerCdtBefore, "no CDT moved");
        assertEq(reward.allowance(address(vault), ROUTER), 0, "approval reset");
    }

    /// @notice The old path swapped the ROUTER's own balance: a stray reward
    ///         balance on the router must not be swept by a crank.
    function test_compoundRewards_doesNotSweepRouterBalance() public {
        _etchRouter(10_000);
        vm.startPrank(OWNER);
        reward.mint(ROUTER, 500e18); // stray balance on the router
        reward.mint(address(vault), 100e18);
        vm.stopPrank();

        vm.prank(KEEPER);
        vault.compoundRewards();

        assertEq(reward.balanceOf(ROUTER), 600e18, "router keeps the stray 500 plus the 100 it was paid");
        assertEq(reward.balanceOf(address(vault)), 0);
    }
}
