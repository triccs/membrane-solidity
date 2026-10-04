// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC4626} from "@openzeppelin/contracts/interfaces/IERC4626.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {IExternalVenue4626} from "../../contracts/interfaces/IExternalVenue4626.sol";
import {IAaveV3PoolMinimal} from "../../contracts/interfaces/IAaveV3PoolMinimal.sol";
import {IStakedUsdeMinimal} from "../../contracts/interfaces/IStakedUsdeMinimal.sol";
import {IYearnV2VaultMinimal} from "../../contracts/interfaces/IYearnV2VaultMinimal.sol";
import {IMorphoVaultV2Marker} from "../../contracts/interfaces/IMorphoVaultV2Marker.sol";
import {MembraneToken} from "../../contracts/lib/Tokenfactory.sol";
import {DeploymentVaultAaveV3} from "../../contracts/vaults/DeploymentVaultAaveV3.sol";
import {DeploymentVaultFactory} from "../../contracts/vaults/DeploymentVaultFactory.sol";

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
        assertEq(IExternalVenue4626.deposit.selector, IERC4626.deposit.selector);
        assertEq(IExternalVenue4626.withdraw.selector, IERC4626.withdraw.selector);
        assertEq(IExternalVenue4626.redeem.selector, IERC4626.redeem.selector);
        assertEq(IExternalVenue4626.maxWithdraw.selector, IERC4626.maxWithdraw.selector);
        assertEq(IExternalVenue4626.maxDeposit.selector, IERC4626.maxDeposit.selector);
        assertEq(IExternalVenue4626.previewRedeem.selector, IERC4626.previewRedeem.selector);
        assertEq(IExternalVenue4626.balanceOf.selector, IERC20.balanceOf.selector);
        // Literal keccak pins (belt + suspenders against OZ drift):
        assertEq(
            IExternalVenue4626.withdraw.selector,
            bytes4(keccak256("withdraw(uint256,address,address)"))
        );
        assertEq(
            IExternalVenue4626.deposit.selector, bytes4(keccak256("deposit(uint256,address)"))
        );
    }

    /// @dev Negative control: the detector must FAIL on the wrong variant.
    function test_IExternalVenue4626_NegativeControl() public pure {
        // A single-arg "withdraw(uint256)" (ERC-20-wrapper style) is NOT
        // the 4626 selector — if these ever matched, the pin is broken.
        assertTrue(
            IExternalVenue4626.withdraw.selector != bytes4(keccak256("withdraw(uint256)"))
        );
    }

    // -----------------------------------------------------------------
    // IAaveV3PoolMinimal — pinned to aave-v3-core IPool (Pool V3,
    // mainnet 0x87870Bca3F3fD6335C3F4ce8392D69350B4fA4E2).
    // -----------------------------------------------------------------

    function test_IAaveV3PoolMinimal_AbiMatches() public pure {
        assertEq(
            IAaveV3PoolMinimal.supply.selector,
            bytes4(keccak256("supply(address,uint256,address,uint16)"))
        );
        assertEq(
            IAaveV3PoolMinimal.withdraw.selector,
            bytes4(keccak256("withdraw(address,uint256,address)"))
        );
    }

    /// @dev B1: the two Aave >= 3.1 reads `_venueLiquid` relies on
    ///      (aave-v3-origin `src/contracts/interfaces/IPool.sol`).
    function test_IAaveV3PoolMinimal_B1Reads_AbiMatches() public pure {
        assertEq(
            IAaveV3PoolMinimal.getVirtualUnderlyingBalance.selector,
            bytes4(keccak256("getVirtualUnderlyingBalance(address)"))
        );
        assertEq(
            IAaveV3PoolMinimal.getConfiguration.selector,
            bytes4(keccak256("getConfiguration(address)"))
        );
    }

    /// @dev Negative control: Aave V2's deposit() is NOT V3's supply().
    function test_IAaveV3PoolMinimal_NegativeControl() public pure {
        assertTrue(
            IAaveV3PoolMinimal.supply.selector
                != bytes4(keccak256("deposit(address,uint256,address,uint16)"))
        );
        // The struct getter the interface deliberately avoids must not alias
        // the one-word config read.
        assertTrue(
            IAaveV3PoolMinimal.getConfiguration.selector
                != bytes4(keccak256("getReserveData(address)"))
        );
    }

    // -----------------------------------------------------------------
    // IMorphoVaultV2Marker — pinned to morpho-org/vault-v2 VaultV2
    // (`address public liquidityAdapter`). Admission-only (B2).
    // -----------------------------------------------------------------

    function test_IMorphoVaultV2Marker_AbiMatches() public pure {
        assertEq(
            IMorphoVaultV2Marker.liquidityAdapter.selector,
            bytes4(keccak256("liquidityAdapter()"))
        );
    }

    /// @dev Negative control: V2's sibling `liquidityData()` bytes getter is
    ///      not the marker.
    function test_IMorphoVaultV2Marker_NegativeControl() public pure {
        assertTrue(
            IMorphoVaultV2Marker.liquidityAdapter.selector != bytes4(keccak256("liquidityData()"))
        );
    }

    // -----------------------------------------------------------------
    // IStakedUsdeMinimal — pinned to Ethena StakedUSDeV2
    // (mainnet 0x9D39A5DE30e57443BfF2A8307A4256c8797A3497).
    // -----------------------------------------------------------------

    function test_IStakedUsdeMinimal_AbiMatches() public pure {
        assertEq(
            IStakedUsdeMinimal.cooldownDuration.selector,
            bytes4(keccak256("cooldownDuration()"))
        );
        assertEq(
            IStakedUsdeMinimal.cooldownShares.selector,
            bytes4(keccak256("cooldownShares(uint256)"))
        );
        assertEq(IStakedUsdeMinimal.unstake.selector, bytes4(keccak256("unstake(address)")));
    }

    /// @dev Negative control: the two-arg cooldownShares variant (owner
    ///      param) from pre-V2 drafts must NOT match.
    function test_IStakedUsdeMinimal_NegativeControl() public pure {
        assertTrue(
            IStakedUsdeMinimal.cooldownShares.selector
                != bytes4(keccak256("cooldownShares(uint256,address)"))
        );
    }

    // -----------------------------------------------------------------
    // IYearnV2VaultMinimal — pinned to the Yearn V2 Vault API v0.4.x
    // (Vyper; e.g. yvUSDC 0xa354F35829Ae975e850e23e9615b11Da1B3dC4DE).
    // Yearn V3 is ERC-4626 and goes through DeploymentVault4626.
    // -----------------------------------------------------------------

    function test_IYearnV2VaultMinimal_AbiMatches() public pure {
        assertEq(IYearnV2VaultMinimal.token.selector, bytes4(keccak256("token()")));
        assertEq(
            IYearnV2VaultMinimal.pricePerShare.selector, bytes4(keccak256("pricePerShare()"))
        );
        assertEq(IYearnV2VaultMinimal.deposit.selector, bytes4(keccak256("deposit(uint256)")));
        assertEq(
            IYearnV2VaultMinimal.withdraw.selector,
            bytes4(keccak256("withdraw(uint256,address)"))
        );
        assertEq(
            IYearnV2VaultMinimal.availableDepositLimit.selector,
            bytes4(keccak256("availableDepositLimit()"))
        );
    }

    /// @dev Negative control: V2's share-denominated withdraw is NOT the
    ///      4626 asset-denominated three-arg withdraw — mixing them
    ///      mis-encodes calldata (the exact SwapRouter-class failure L0
    ///      exists to catch).
    function test_IYearnV2VaultMinimal_NegativeControl() public pure {
        assertTrue(
            IYearnV2VaultMinimal.withdraw.selector
                != bytes4(keccak256("withdraw(uint256,address,address)"))
        );
        assertTrue(
            IYearnV2VaultMinimal.deposit.selector != bytes4(keccak256("deposit(uint256,address)"))
        );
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

    // -----------------------------------------------------------------
    // B1 fork conformance — REAL Aave v3 Core USDC bytecode, block-pinned.
    //
    // State constructed: high utilization plus a donation, i.e. the reserve's
    // booked (virtual) liquidity is BELOW the vault's position while the
    // aToken's USDC balance is far ABOVE it. Built by lowering the reserve's
    // `virtualUnderlyingBalance` word (located by search and verified through
    // the pool's own getter, so a layout mismatch fails loudly instead of
    // passing silently) and transferring USDC straight to the aToken. The
    // real Pool code then runs its real `withdraw` with its real checked
    // subtraction. Assertion: the probe never exceeds booked liquidity, and a
    // withdraw at `maxWithdraw` delivers the full USDC balance delta.
    //
    // Pre-fix (`min(position, usdc.balanceOf(aToken))`) the probe reads the
    // donated token balance, the withdraw asks above booked liquidity, the
    // pool panics, `_venueWithdraw` swallows it, and the user is paid only
    // the idle buffer for shares burned at the full `maxWithdraw`.
    // -----------------------------------------------------------------

    /// @dev Ethereum mainnet, March 2025: Aave Core on v3.3 (virtual
    ///      accounting live). Override with B1_FORK_BLOCK.
    uint256 internal constant B1_FORK_BLOCK = 22_000_000;
    /// @dev Aave V3 PoolStorage `_reserves` mapping slot (52 slots of
    ///      VersionedInitializable precede it). Tried first; a full search
    ///      runs if the layout differs.
    uint256 internal constant AAVE_RESERVES_SLOT = 52;

    function test_ForkConformance_AaveV3_B1_probeReadsBookedLiquidity() public {
        string memory url = vm.envOr("FORK_URL", string(""));
        if (bytes(url).length == 0) {
            vm.skip(true);
            return;
        }
        vm.createSelectFork(url, vm.envOr("B1_FORK_BLOCK", B1_FORK_BLOCK));
        IAaveV3PoolMinimal pool = IAaveV3PoolMinimal(AAVE_V3_POOL);

        // Reserve sanity through the declared surface (decodes ⇒ ABI match).
        uint256 cfg = pool.getConfiguration(USDC_MAINNET);
        assertTrue(cfg & (1 << 56) != 0, "USDC reserve ACTIVE (bit 56)");
        assertTrue(cfg & (1 << 60) == 0, "USDC reserve not PAUSED (bit 60)");

        DeploymentVaultAaveV3 dv = _forkAaveDv();
        address alice = address(0xA11CE5);
        deal(USDC_MAINNET, alice, 100_000e6);
        vm.startPrank(alice);
        IERC20(USDC_MAINNET).approve(address(dv), 100_000e6);
        dv.deposit(100_000e6, alice);
        vm.stopPrank();
        uint256 position = IERC20(AUSDC).balanceOf(address(dv));
        assertGt(position, 90_000e6, "the deposit reached Aave");

        // High utilization: booked liquidity falls to half the position...
        _setVirtualUnderlyingBalance(AAVE_V3_POOL, USDC_MAINNET, position / 2);
        uint256 booked = pool.getVirtualUnderlyingBalance(USDC_MAINNET);
        // ...and a donation sits on the aToken on top of everything else.
        deal(USDC_MAINNET, address(this), 1_000e6);
        IERC20(USDC_MAINNET).transfer(AUSDC, 1_000e6);
        assertGt(IERC20(USDC_MAINNET).balanceOf(AUSDC), position, "aToken holds > position");

        uint256 probe = dv.extVenueLiquid();
        assertLe(probe, booked, "B1: probe reads above booked liquidity");
        assertEq(probe, booked, "B1: probe reads exactly booked liquidity");

        uint256 maxW = dv.maxWithdraw(alice);
        uint256 pre = IERC20(USDC_MAINNET).balanceOf(alice);
        vm.prank(alice);
        dv.withdraw(maxW, alice, alice);
        assertEq(
            IERC20(USDC_MAINNET).balanceOf(alice) - pre,
            maxW,
            "B1: shares burned for USDC the pool never paid"
        );
    }

    /// @dev A USDC DeploymentVaultAaveV3 through the real factory and its
    ///      funded probe. The Transmuter / LE / Cdp / router are inert stubs:
    ///      this test exercises the venue leg only (`extVenueLiquid`,
    ///      `maxWithdraw`, `withdraw`), none of which reach them.
    function _forkAaveDv() internal returns (DeploymentVaultAaveV3 dv) {
        MembraneToken cdtToken = new MembraneToken("CDT", "CDT", address(this));
        DeploymentVaultFactory f = new DeploymentVaultFactory(
            address(this), // owner
            address(0x6060), // governance (must differ from owner)
            address(cdtToken),
            USDC_MAINNET,
            address(0x7777), // transmuter stub
            address(0x1E1E), // LE stub
            address(0xCDD), // Cdp stub (code-less ⇒ the accrual poke is skipped)
            address(0x50aa) // router stub
        );
        f.registerImplementation(bytes32("aave-v3"), address(new DeploymentVaultAaveV3()));
        deal(USDC_MAINNET, address(this), 1_000e6);
        IERC20(USDC_MAINNET).approve(address(f), 1_000e6);
        dv = DeploymentVaultAaveV3(
            f.createVault(
                bytes32("aave-v3"),
                USDC_MAINNET,
                "dvA",
                "dvA",
                abi.encode(AAVE_V3_POOL, AUSDC),
                1_000e6
            )
        );
    }

    /// @dev Locate the reserve's `virtualUnderlyingBalance` (a uint128 half
    ///      of one ReserveData word) by its current value, overwrite it, and
    ///      prove the write through the pool's own getter.
    function _setVirtualUnderlyingBalance(address poolAddr, address asset, uint256 target)
        internal
    {
        uint256 booked = IAaveV3PoolMinimal(poolAddr).getVirtualUnderlyingBalance(asset);
        require(booked != 0 && booked != target, "fork: unusable booked balance");
        (bytes32 slot, bool high) = _findHalfWord(poolAddr, asset, AAVE_RESERVES_SLOT, booked);
        if (slot == bytes32(0)) {
            for (uint256 base = 0; base < 128 && slot == bytes32(0); base++) {
                if (base == AAVE_RESERVES_SLOT) continue;
                (slot, high) = _findHalfWord(poolAddr, asset, base, booked);
            }
        }
        require(slot != bytes32(0), "fork: virtualUnderlyingBalance word not found");
        uint256 w = uint256(vm.load(poolAddr, slot));
        uint256 lo = type(uint128).max;
        w = high ? (w & lo) | (target << 128) : (w & ~lo) | target;
        vm.store(poolAddr, slot, bytes32(w));
        assertEq(
            IAaveV3PoolMinimal(poolAddr).getVirtualUnderlyingBalance(asset),
            target,
            "fork: the write did not land on virtualUnderlyingBalance"
        );
    }

    function _findHalfWord(address poolAddr, address asset, uint256 base, uint256 value)
        internal
        view
        returns (bytes32 slot, bool high)
    {
        uint256 root = uint256(keccak256(abi.encode(asset, base)));
        for (uint256 off = 0; off < 16; off++) {
            bytes32 s = bytes32(root + off);
            uint256 w = uint256(vm.load(poolAddr, s));
            if (w >> 128 == value) return (s, true);
            if (uint128(w) == value) return (s, false);
        }
    }
}
