// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {DeploymentVault4626} from "../../contracts/vaults/DeploymentVault4626.sol";
import {DeploymentVaultFactory} from "../../contracts/vaults/DeploymentVaultFactory.sol";
import {UniswapV3SellWallRouter, ISwapRouter} from "../../contracts/UniswapV3SellWallRouter.sol";
import {DVFixture} from "./DVFixture.sol";
import {TestERC20, MockOracle} from "../UniswapV3SellWallRouter.t.sol";

/// @notice Constant-product (x*y=k, no fee) two-token pool behind the V3
///         `exactInput` ABI. Direction comes from the path endpoints, so the
///         SAME pool serves the vault's sale and an attacker's front/back-run
///         — a sandwich here moves real reserves, not a settable output.
contract CpPoolSwapRouter is ISwapRouter {
    IERC20 public immutable a;
    IERC20 public immutable b;

    constructor(IERC20 a_, IERC20 b_) {
        a = a_;
        b = b_;
    }

    function exactInput(ExactInputParams calldata p) external payable returns (uint256 out) {
        IERC20 tin = IERC20(address(bytes20(p.path[:20])));
        IERC20 tout = IERC20(address(bytes20(p.path[p.path.length - 20:])));
        require((tin == a && tout == b) || (tin == b && tout == a), "pair");
        uint256 rIn = tin.balanceOf(address(this));
        uint256 rOut = tout.balanceOf(address(this));
        tin.transferFrom(msg.sender, address(this), p.amountIn);
        out = (rOut * p.amountIn) / (rIn + p.amountIn);
        require(out >= p.amountOutMinimum, "Too little received");
        tout.transfer(p.recipient, out);
    }
}

/// @notice DeploymentVault4626 whose `_claimRewards` hands back a test-set
///         reward balance — the production variants claim nothing, so the
///         sale branch of `compoundRewards` is otherwise unreachable.
contract RewardVault4626 is DeploymentVault4626 {
    address public rewardToken;
    uint256 public pending;

    function setPending(address token, uint256 amount) external {
        rewardToken = token;
        pending = amount;
    }

    function _claimRewards() internal override returns (address[] memory t, uint256[] memory amt) {
        if (rewardToken == address(0)) return (t, amt);
        t = new address[](1);
        amt = new uint256[](1);
        t[0] = rewardToken;
        amt[0] = pending;
        pending = 0;
    }
}

/// @notice Board Q26-V1 (2026-10-28): `compoundRewards` sold rewards with
///         `minCdtOut = 0`, leaving only the router's 90%-loose sell-wall
///         floor. Any caller could sandwich the permissionless crank down to
///         ~10% of oracle value. The fix floors each sale at oracle value
///         less REWARD_SALE_TOLERANCE_BPS (3%) and skips on an unsafe oracle.
///         The liquidation sell wall keeps its wide default (owner ruling).
contract RewardSaleFloorTest is DVFixture {
    UniswapV3SellWallRouter internal sellWall;
    CpPoolSwapRouter internal pool;
    MockOracle internal oracle;
    TestERC20 internal rwd;
    RewardVault4626 internal vault;

    address internal constant ATTACKER = address(0xBAD);
    bytes32 internal constant RWD_DENOM = bytes32("RWD");
    bytes32 internal constant CDT_DENOM = bytes32("CDT");

    uint256 internal constant REWARD = 100e18;
    // Oracle: 1 RWD = 2 CDT ⇒ the reward is worth 200 CDT; 3% floor = 194.
    uint256 internal constant ORACLE_VALUE = 200e18;
    uint256 internal constant FLOOR = 194e18;
    // Pool at the oracle price, deep enough that an honest sale loses ~1%.
    uint256 internal constant POOL_RWD = 10_000e18;
    uint256 internal constant POOL_CDT = 20_000e18;

    function setUp() public override {
        super.setUp();
        rwd = new TestERC20("Reward", "RWD", 18);
        oracle = new MockOracle();
        oracle.setPrice(CDT_DENOM, 1e18);
        oracle.setPrice(RWD_DENOM, 2e18);
        pool = new CpPoolSwapRouter(IERC20(address(rwd)), IERC20(address(cdt)));
        rwd.mint(address(pool), POOL_RWD);
        vm.prank(OWNER);
        cdt.mint(address(pool), POOL_CDT);

        sellWall = new UniswapV3SellWallRouter(
            OWNER, GOV, CDP, address(oracle), address(pool), CDT_DENOM, address(cdt)
        );
        vm.prank(OWNER);
        sellWall.setSwapConfig(address(rwd), RWD_DENOM, abi.encodePacked(address(rwd), uint24(3000), address(cdt)));

        DeploymentVaultFactory f = new DeploymentVaultFactory(
            OWNER, GOV, address(cdt), address(usdc), address(transmuter), LE, CDP, address(sellWall)
        );
        RewardVault4626 impl = new RewardVault4626();
        vm.startPrank(OWNER);
        f.registerImplementation(bytes32("reward"), address(impl));
        sellWall.setVaultFactory(address(f)); // as deployed: vaults may call sellToCdt
        vm.stopPrank();
        vm.startPrank(CREATOR);
        cdt.approve(address(f), type(uint256).max);
        vault = RewardVault4626(
            f.createVault(bytes32("reward"), address(cdt), "dvR", "dvR", abi.encode(address(venueCdt)), 10_000e18)
        );
        vm.stopPrank();

        rwd.mint(address(vault), REWARD);
        vault.setPending(address(rwd), REWARD);

        rwd.mint(ATTACKER, 1_000_000e18);
        vm.prank(OWNER);
        cdt.mint(ATTACKER, 1_000_000e18);
        vm.startPrank(ATTACKER);
        rwd.approve(address(pool), type(uint256).max);
        cdt.approve(address(pool), type(uint256).max);
        vm.stopPrank();
    }

    function _attackerSwap(address tin, address tout, uint256 amt) internal returns (uint256) {
        vm.prank(ATTACKER);
        return pool.exactInput(
            ISwapRouter.ExactInputParams({
                path: abi.encodePacked(tin, uint24(3000), tout),
                recipient: ATTACKER,
                deadline: block.timestamp,
                amountIn: amt,
                amountOutMinimum: 0
            })
        );
    }

    // -----------------------------------------------------------------
    // The vector, shown against the router alone (pre-fix behaviour)
    // -----------------------------------------------------------------

    /// @dev Negative control: the router's own floor at the 90% default
    ///      admits a sale at ~11% of oracle value when the caller passes 0 —
    ///      exactly what `compoundRewards` used to pass.
    function test_routerAlone_minOutZero_isSandwichable() public {
        _attackerSwap(address(rwd), address(cdt), 20_000e18); // front-run
        rwd.mint(address(this), REWARD);
        rwd.approve(address(sellWall), REWARD);
        uint256 out = sellWall.sellToCdtFrom(address(rwd), REWARD, 0);
        assertLt(out, ORACLE_VALUE / 5, "control: router admits a >80% loss");
        assertGe(out, ORACLE_VALUE / 10, "control: the 90% floor still binds");
    }

    // -----------------------------------------------------------------
    // compoundRewards: sandwiched ⇒ refused; honest ⇒ ≥ floor
    // -----------------------------------------------------------------

    function test_compound_sandwiched_refusesSale_noValueMoves() public {
        _attackerSwap(address(rwd), address(cdt), 20_000e18); // front-run
        uint256 taBefore = vault.totalAssets();
        uint256 poolCdtBefore = cdt.balanceOf(address(pool));

        vm.prank(ATTACKER);
        vault.compoundRewards();

        // Attacker wants: the vault's RWD in the pool at a crushed price.
        // Got: nothing — the sale reverted inside the try, state untouched.
        assertEq(rwd.balanceOf(address(vault)), REWARD, "reward must stay held");
        assertEq(rwd.balanceOf(address(sellWall)), 0, "nothing stranded at the router");
        assertEq(rwd.allowance(address(vault), address(sellWall)), 0, "allowance cleared");
        assertEq(vault.totalAssets(), taBefore, "no CDT credited");
        assertEq(cdt.balanceOf(address(pool)), poolCdtBefore, "no CDT left the pool");
    }

    function test_compound_honest_creditsAtLeastFloor() public {
        uint256 taBefore = vault.totalAssets();
        vault.compoundRewards();
        uint256 credited = vault.totalAssets() - taBefore;
        assertEq(rwd.balanceOf(address(vault)), 0, "reward sold");
        assertGe(credited, FLOOR, "credited below the oracle floor");
        assertLe(credited, ORACLE_VALUE, "credited above oracle value (pool at oracle price)");
    }

    /// @dev Two-sided boundary (N10). Attacker direction: DOWN — they profit
    ///      from every CDT the vault does not receive. The largest front-run
    ///      the floor admits leaves the vault ≥ FLOOR; one wei more is refused.
    function test_compound_floorBoundary_isExactlyThreePercent() public {
        // Find the largest front-run X keeping the vault sale ≥ FLOOR by
        // bisection on a snapshot, then check both sides of it.
        uint256 lo = 0;
        uint256 hi = 1_000e18;
        uint256 snap = vm.snapshotState();
        while (hi - lo > 1e9) {
            uint256 mid = (lo + hi) / 2;
            _attackerSwap(address(rwd), address(cdt), mid);
            uint256 rIn = rwd.balanceOf(address(pool));
            uint256 rOut = cdt.balanceOf(address(pool));
            uint256 quote = (rOut * REWARD) / (rIn + REWARD);
            vm.revertToState(snap);
            if (quote >= FLOOR) lo = mid;
            else hi = mid;
        }
        uint256 ta0 = vault.totalAssets();
        _attackerSwap(address(rwd), address(cdt), lo);
        vault.compoundRewards();
        assertGe(vault.totalAssets() - ta0, FLOOR, "admitted sale must clear the floor");
        vm.revertToState(snap);

        _attackerSwap(address(rwd), address(cdt), hi);
        vault.compoundRewards();
        assertEq(vault.totalAssets(), ta0, "sale past the floor must be refused");
        assertEq(rwd.balanceOf(address(vault)), REWARD);
    }

    /// @dev Any front-run size: the vault either credits ≥ FLOOR or moves
    ///      nothing. Never a partial loss below the floor.
    function testFuzz_compound_sandwich_neverBelowFloor(uint256 frontRun) public {
        frontRun = bound(frontRun, 0, 500_000e18);
        if (frontRun > 0) _attackerSwap(address(rwd), address(cdt), frontRun);
        uint256 ta0 = vault.totalAssets();
        vm.prank(ATTACKER);
        vault.compoundRewards();
        uint256 credited = vault.totalAssets() - ta0;
        if (rwd.balanceOf(address(vault)) == 0) {
            assertGe(credited, FLOOR, "sold below the oracle floor");
        } else {
            assertEq(rwd.balanceOf(address(vault)), REWARD, "partial sale");
            assertEq(credited, 0, "credit without a sale");
        }
    }

    function test_compound_unsafeOracle_skipsAndRetries() public {
        oracle.setUnsafe(RWD_DENOM, true);
        uint256 ta0 = vault.totalAssets();
        vault.compoundRewards();
        assertEq(rwd.balanceOf(address(vault)), REWARD, "no sale on an unsafe oracle");
        assertEq(vault.totalAssets(), ta0);

        // Oracle recovers: the reward is still held, a later crank sells it.
        oracle.setUnsafe(RWD_DENOM, false);
        vault.setPending(address(rwd), REWARD);
        vault.compoundRewards();
        assertEq(rwd.balanceOf(address(vault)), 0);
        assertGe(vault.totalAssets() - ta0, FLOOR);
    }

    /// @dev A reward worth 0 CDT at the oracle quotes a 0 floor — selling it
    ///      with no floor would reopen the vector, so it is skipped and held.
    function test_compound_dustQuotingZero_skips() public {
        oracle.setPrice(RWD_DENOM, 1e17);
        rwd.mint(address(vault), 1);
        vault.setPending(address(rwd), 1); // 1 wei × 0.1 CDT = 0 CDT
        uint256 ta0 = vault.totalAssets();
        vault.compoundRewards();
        assertEq(rwd.balanceOf(address(vault)), REWARD + 1, "dust must stay held");
        assertEq(vault.totalAssets(), ta0);
    }

    function test_compound_unsafeCdtOracle_skips() public {
        oracle.setUnsafe(CDT_DENOM, true);
        vault.compoundRewards();
        assertEq(rwd.balanceOf(address(vault)), REWARD);
    }

    // -----------------------------------------------------------------
    // Liquidation sell wall: untouched, still wide
    // -----------------------------------------------------------------

    /// @dev Owner ruling 2026-10-28: the sell wall must never be blocked, so
    ///      the CDP path keeps `minCdtOut = 0` and the 90% default. A sale at
    ///      ~15% of oracle value still executes for the CDP.
    function test_liquidationSellWall_stillExecutesAtWideSlippage() public {
        assertEq(sellWall.maxSlippage(), 90e16, "router default unchanged");
        _attackerSwap(address(rwd), address(cdt), 15_000e18); // dislocated pool
        rwd.mint(address(sellWall), REWARD); // CDP pushes seized collateral
        uint256 pre = cdt.balanceOf(CDP);
        vm.prank(CDP);
        uint256 out = sellWall.sellToCdt(address(rwd), REWARD, 0);
        assertEq(cdt.balanceOf(CDP) - pre, out, "CDT delivered to the CDP");
        assertLt(out, FLOOR, "sold far below the vault floor");
        assertGe(out, ORACLE_VALUE / 10, "router floor still binds at 10%");
    }
}
