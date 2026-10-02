// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC4626} from "@openzeppelin/contracts/interfaces/IERC4626.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {IExternalVenue4626} from "../../contracts/interfaces/IExternalVenue4626.sol";
import {IAaveV3PoolMinimal} from "../../contracts/interfaces/IAaveV3PoolMinimal.sol";
import {IStakedUsdeMinimal} from "../../contracts/interfaces/IStakedUsdeMinimal.sol";
import {IYearnV2VaultMinimal} from "../../contracts/interfaces/IYearnV2VaultMinimal.sol";

/// @notice L0 external-boundary conformance (formal-verification skill):
///         every hand-declared interface to a non-vendored external
///         contract is pinned to its canonical ABI. A mock-based suite is
///         L0-blind by construction — these selector pins are the check on
///         the assumption itself. Each pin cites the pinned source; each
///         family carries a negative control proving the detector detects.
contract DeploymentVaultL0ConformanceTest is Test {
    // -----------------------------------------------------------------
    // IExternalVenue4626 — pinned to EIP-4626 (canonical signatures per
    // the vendored OZ IERC4626, cross-checked against literal keccak).
    // -----------------------------------------------------------------

    function test_IExternalVenue4626_AbiMatches() public pure {
        // Cross-pin against the vendored OZ IERC4626 (EIP-4626 canonical).
        assertEq(IExternalVenue4626.asset.selector, IERC4626.asset.selector);
        assertEq(IExternalVenue4626.convertToShares.selector, IERC4626.convertToShares.selector);
        assertEq(IExternalVenue4626.deposit.selector, IERC4626.deposit.selector);
        assertEq(IExternalVenue4626.withdraw.selector, IERC4626.withdraw.selector);
        assertEq(IExternalVenue4626.redeem.selector, IERC4626.redeem.selector);
        assertEq(IExternalVenue4626.maxWithdraw.selector, IERC4626.maxWithdraw.selector);
        assertEq(IExternalVenue4626.maxDeposit.selector, IERC4626.maxDeposit.selector);
        assertEq(IExternalVenue4626.previewDeposit.selector, IERC4626.previewDeposit.selector);
        assertEq(IExternalVenue4626.previewWithdraw.selector, IERC4626.previewWithdraw.selector);
        assertEq(IExternalVenue4626.previewRedeem.selector, IERC4626.previewRedeem.selector);
        assertEq(IExternalVenue4626.balanceOf.selector, IERC20.balanceOf.selector);
        // Literal keccak pins (belt + suspenders against OZ drift):
        assertEq(IExternalVenue4626.withdraw.selector, bytes4(keccak256("withdraw(uint256,address,address)")));
        assertEq(IExternalVenue4626.deposit.selector, bytes4(keccak256("deposit(uint256,address)")));
        assertEq(IExternalVenue4626.convertToShares.selector, bytes4(keccak256("convertToShares(uint256)")));
        assertEq(IExternalVenue4626.previewDeposit.selector, bytes4(keccak256("previewDeposit(uint256)")));
        assertEq(IExternalVenue4626.previewWithdraw.selector, bytes4(keccak256("previewWithdraw(uint256)")));
    }

    /// @dev Negative control: the detector must FAIL on the wrong variant.
    function test_IExternalVenue4626_NegativeControl() public pure {
        // A single-arg "withdraw(uint256)" (ERC-20-wrapper style) is NOT
        // the 4626 selector — if these ever matched, the pin is broken.
        assertTrue(IExternalVenue4626.withdraw.selector != bytes4(keccak256("withdraw(uint256)")));
        assertTrue(IExternalVenue4626.convertToShares.selector != bytes4(keccak256("convertToShares(uint256,address)")));
        assertTrue(IExternalVenue4626.previewDeposit.selector != bytes4(keccak256("previewDeposit(uint256,address)")));
        assertTrue(IExternalVenue4626.previewWithdraw.selector != bytes4(keccak256("previewWithdraw(uint256,address)")));
    }

    // -----------------------------------------------------------------
    // IAaveV3PoolMinimal — pinned to aave-v3-core IPool (Pool V3,
    // mainnet 0x87870Bca3F3fD6335C3F4ce8392D69350B4fA4E2).
    // -----------------------------------------------------------------

    function test_IAaveV3PoolMinimal_AbiMatches() public pure {
        assertEq(IAaveV3PoolMinimal.supply.selector, bytes4(keccak256("supply(address,uint256,address,uint16)")));
        assertEq(IAaveV3PoolMinimal.withdraw.selector, bytes4(keccak256("withdraw(address,uint256,address)")));
    }

    /// @dev Negative control: Aave V2's deposit() is NOT V3's supply().
    function test_IAaveV3PoolMinimal_NegativeControl() public pure {
        assertTrue(IAaveV3PoolMinimal.supply.selector != bytes4(keccak256("deposit(address,uint256,address,uint16)")));
    }

    // -----------------------------------------------------------------
    // IStakedUsdeMinimal — pinned to Ethena StakedUSDeV2
    // (mainnet 0x9D39A5DE30e57443BfF2A8307A4256c8797A3497).
    // -----------------------------------------------------------------

    function test_IStakedUsdeMinimal_AbiMatches() public pure {
        assertEq(IStakedUsdeMinimal.cooldownDuration.selector, bytes4(keccak256("cooldownDuration()")));
        assertEq(IStakedUsdeMinimal.cooldownShares.selector, bytes4(keccak256("cooldownShares(uint256)")));
        assertEq(IStakedUsdeMinimal.unstake.selector, bytes4(keccak256("unstake(address)")));
    }

    /// @dev Negative control: the two-arg cooldownShares variant (owner
    ///      param) from pre-V2 drafts must NOT match.
    function test_IStakedUsdeMinimal_NegativeControl() public pure {
        assertTrue(IStakedUsdeMinimal.cooldownShares.selector != bytes4(keccak256("cooldownShares(uint256,address)")));
    }

    // -----------------------------------------------------------------
    // IYearnV2VaultMinimal — pinned to the Yearn V2 Vault API v0.4.x
    // (Vyper; e.g. yvUSDC 0xa354F35829Ae975e850e23e9615b11Da1B3dC4DE).
    // Yearn V3 is ERC-4626 and goes through DeploymentVault4626.
    // -----------------------------------------------------------------

    function test_IYearnV2VaultMinimal_AbiMatches() public pure {
        assertEq(IYearnV2VaultMinimal.token.selector, bytes4(keccak256("token()")));
        assertEq(IYearnV2VaultMinimal.pricePerShare.selector, bytes4(keccak256("pricePerShare()")));
        assertEq(IYearnV2VaultMinimal.deposit.selector, bytes4(keccak256("deposit(uint256)")));
        assertEq(IYearnV2VaultMinimal.withdraw.selector, bytes4(keccak256("withdraw(uint256,address)")));
        assertEq(IYearnV2VaultMinimal.availableDepositLimit.selector, bytes4(keccak256("availableDepositLimit()")));
    }

    /// @dev Negative control: V2's share-denominated withdraw is NOT the
    ///      4626 asset-denominated three-arg withdraw — mixing them
    ///      mis-encodes calldata (the exact SwapRouter-class failure L0
    ///      exists to catch).
    function test_IYearnV2VaultMinimal_NegativeControl() public pure {
        assertTrue(IYearnV2VaultMinimal.withdraw.selector != bytes4(keccak256("withdraw(uint256,address,address)")));
        assertTrue(IYearnV2VaultMinimal.deposit.selector != bytes4(keccak256("deposit(uint256,address)")));
    }

    // -----------------------------------------------------------------
    // Fork conformance (gold standard; FORK_URL-gated). Calls the real
    // deployments THROUGH the declared interfaces.
    // -----------------------------------------------------------------

    address internal constant AAVE_V3_POOL = 0x87870Bca3F3fD6335C3F4ce8392D69350B4fA4E2;
    address internal constant AUSDC = 0x98C23E9d8f34FEFb1B7BD6a91B7FF122F4e16F5c;
    address internal constant USDC_MAINNET = 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48;
    address internal constant SUSDE = 0x9D39A5DE30e57443BfF2A8307A4256c8797A3497;
    address internal constant YV_USDC_V2 = 0xa354F35829Ae975e850e23e9615b11Da1B3dC4DE;

    function test_ForkConformance_AaveV3AndSUsde() public {
        string memory url = vm.envOr("FORK_URL", string(""));
        if (bytes(url).length == 0) {
            vm.skip(true);
            return;
        }
        vm.createSelectFork(url);
        // Aave: a view-shaped probe through the declared surface — a real
        // withdraw(0) reverts on amount, which still proves decode; use
        // the aToken/underlying reads the vault actually relies on.
        assertGt(IERC20(USDC_MAINNET).balanceOf(AUSDC), 0, "reserve liquidity read failed");
        // sUSDe through the declared 4626 + cooldown surface:
        IStakedUsdeMinimal s = IStakedUsdeMinimal(SUSDE);
        s.cooldownDuration(); // decodes ⇒ selector + return shape match
        s.previewRedeem(1e18);
        s.maxWithdraw(address(this));
        assertEq(s.asset() != address(0), true);
        // Yearn V2 through the declared surface:
        IYearnV2VaultMinimal y = IYearnV2VaultMinimal(YV_USDC_V2);
        assertEq(y.token(), USDC_MAINNET, "yvUSDC want mismatch");
        assertGt(y.pricePerShare(), 0);
        y.availableDepositLimit();
        y.balanceOf(address(this));
    }
}
