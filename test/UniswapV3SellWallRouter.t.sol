// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";

import {UniswapV3SellWallRouter, ISwapRouter, IOracleMin} from "../contracts/UniswapV3SellWallRouter.sol";

contract TestERC20 is ERC20 {
    uint8 private _dec;

    constructor(string memory n, string memory s, uint8 d) ERC20(n, s) {
        _dec = d;
    }

    function decimals() public view override returns (uint8) {
        return _dec;
    }

    function mint(address to, uint256 a) external {
        _mint(to, a);
    }
}

/// @notice Fee-on-transfer ERC20: burns `feeBps` of every transfer. Used to
///         prove `sellToCdtFrom` sells what LANDED, never the nominal amount.
contract FeeOnTransferERC20 is ERC20 {
    uint8 private _dec;
    uint256 public feeBps;

    constructor(string memory n, string memory s, uint8 d, uint256 feeBps_) ERC20(n, s) {
        _dec = d;
        feeBps = feeBps_;
    }

    function decimals() public view override returns (uint8) {
        return _dec;
    }

    function mint(address to, uint256 a) external {
        _mint(to, a);
    }

    function _update(address from, address to, uint256 value) internal override {
        if (from != address(0) && to != address(0)) {
            uint256 fee = (value * feeBps) / 10_000;
            super._update(from, address(0), fee); // burn the fee
            value -= fee;
        }
        super._update(from, to, value);
    }
}

/// @notice Settable-output Uniswap V3 SwapRouter double. Pulls tokenIn via
///         transferFrom (so it verifies the adapter approved it) and mints
///         `output` CDT to the recipient, reverting when output < amountOutMin.
contract MockSwapRouter is ISwapRouter {
    TestERC20 public cdt;
    uint256 public output;
    uint256 public lastAmountOutMinimum;
    uint256 public lastAmountIn;
    address public lastTokenIn;

    constructor(TestERC20 cdt_) {
        cdt = cdt_;
    }

    function setOutput(uint256 o) external {
        output = o;
    }

    function exactInput(ExactInputParams calldata p) external payable returns (uint256) {
        lastTokenIn = address(bytes20(p.path[:20]));
        lastAmountOutMinimum = p.amountOutMinimum;
        lastAmountIn = p.amountIn;
        IERC20(lastTokenIn).transferFrom(msg.sender, address(this), p.amountIn);
        require(output >= p.amountOutMinimum, "STF"); // simulate slippage revert
        cdt.mint(p.recipient, output);
        return output;
    }
}

contract MockOracle is IOracleMin {
    mapping(bytes32 => uint256) public prices;
    mapping(bytes32 => bool) public unsafe;

    function setPrice(bytes32 a, uint256 p) external {
        prices[a] = p;
    }

    function setUnsafe(bytes32 a, bool u) external {
        unsafe[a] = u;
    }

    function getPrice(bytes32 a) external view returns (uint256, uint256) {
        return (prices[a], block.timestamp);
    }

    function isPriceSafe(bytes32 a) external view returns (bool) {
        return !unsafe[a];
    }
}

contract UniswapV3SellWallRouterTest is Test {
    UniswapV3SellWallRouter internal adapter;
    MockSwapRouter internal router;
    MockOracle internal oracle;
    TestERC20 internal cdt;
    TestERC20 internal atom;

    address internal constant OWNER = address(0xA11CE);
    address internal constant GOV = address(0xB0B);
    address internal constant CDP = address(0xCD9);

    bytes32 internal constant CDT_DENOM = bytes32("CDT");
    bytes32 internal constant ATOM_DENOM = bytes32("ATOM");

    function setUp() public {
        cdt = new TestERC20("Membrane CDT", "CDT", 18);
        atom = new TestERC20("Cosmos Hub", "ATOM", 18);
        oracle = new MockOracle();
        oracle.setPrice(CDT_DENOM, 1e18);
        oracle.setPrice(ATOM_DENOM, 1e18);
        router = new MockSwapRouter(cdt);

        adapter = new UniswapV3SellWallRouter(OWNER, GOV, CDP, address(oracle), address(router), CDT_DENOM, address(cdt));

        vm.prank(OWNER);
        adapter.setSwapConfig(address(atom), ATOM_DENOM, _path(address(atom), 3000, address(cdt)));
    }

    function _path(address a, uint24 fee, address b) internal pure returns (bytes memory) {
        return abi.encodePacked(a, fee, b);
    }

    /// @notice Mimic the CDP: send `amt` of `token` to the adapter, then (as CDP)
    ///         call sellToCdt.
    function _sell(TestERC20 token, uint256 amt) internal returns (uint256) {
        token.mint(address(adapter), amt);
        vm.prank(CDP);
        return adapter.sellToCdt(address(token), amt, 0);
    }

    // ---- L0: external-boundary conformance ----

    /// @notice Pins the adapter's hand-declared `ISwapRouter` to the canonical
    ///         Uniswap V3 SwapRouter (v1) ABI. A self-written mock cannot catch
    ///         interface drift (it encodes the same assumption), so we assert the
    ///         selector against the verbatim canonical signature. SwapRouter02
    ///         dropped `deadline` from `ExactInputParams` -> a DIFFERENT selector;
    ///         if anyone edits the struct (e.g. to target 02) without re-aligning
    ///         the wired router address, this test fails.
    /// @dev    Canonical: @uniswap/v3-periphery ISwapRouter.exactInput, v1
    ///         SwapRouter 0xE592427A0AEce92De3Edee1F18E0157C05861564.
    function test_ISwapRouter_AbiMatchesV1() public pure {
        bytes4 canonical = bytes4(keccak256("exactInput((bytes,address,uint256,uint256,uint256))"));
        assertTrue(
            ISwapRouter.exactInput.selector == canonical,
            "ISwapRouter drifted from Uniswap V3 SwapRouter v1 (SwapRouter02 has no `deadline`)"
        );
    }

    // ---- happy path ----

    function test_HappyPath_SwapsToCdtAtFloor() public {
        router.setOutput(100e18); // full oracle value
        uint256 out = _sell(atom, 100e18);

        assertEq(out, 100e18, "returns swap output");
        assertEq(cdt.balanceOf(CDP), 100e18, "CDT delivered to the CDP");
        // floor = expectedCdt(100) * (1 - 90%) = 10 CDT
        assertEq(router.lastAmountOutMinimum(), 10e18, "90% slippage floor passed to router");
        assertEq(atom.allowance(address(adapter), address(router)), 0, "approval reset to 0");
    }

    // ---- slippage floor ----

    function test_Floor90_RevertsBelow_SucceedsAtFloor() public {
        atom.mint(address(adapter), 100e18);
        router.setOutput(9e18); // below the 10 CDT floor
        vm.prank(CDP);
        vm.expectRevert(bytes("STF"));
        adapter.sellToCdt(address(atom), 100e18, 0);

        router.setOutput(10e18); // exactly at the floor
        vm.prank(CDP);
        uint256 out = adapter.sellToCdt(address(atom), 100e18, 0);
        assertEq(out, 10e18);
    }

    function test_TighterSlippage_RaisesFloor() public {
        vm.prank(OWNER);
        adapter.setMaxSlippage(5e16); // 5%
        router.setOutput(100e18);
        _sell(atom, 100e18);
        assertEq(router.lastAmountOutMinimum(), 95e18, "5% slippage => 95% floor");
    }

    function test_CallerMinCdtOut_OverridesLowerFloor() public {
        // Caller passes a tighter bound than the 90% floor — the higher wins.
        atom.mint(address(adapter), 100e18);
        router.setOutput(50e18);
        vm.prank(CDP);
        adapter.sellToCdt(address(atom), 100e18, 50e18); // minCdtOut 50 > floor 10
        assertEq(router.lastAmountOutMinimum(), 50e18, "caller bound used when higher");
    }

    function test_MultiHopPath_SwapsThroughMid() public {
        TestERC20 mid = new TestERC20("WETH", "WETH", 18);
        vm.prank(OWNER);
        adapter.setSwapConfig(
            address(atom), ATOM_DENOM, abi.encodePacked(address(atom), uint24(3000), address(mid), uint24(500), address(cdt))
        );
        router.setOutput(100e18);
        uint256 out = _sell(atom, 100e18);
        assertEq(out, 100e18, "multi-hop path routes to CDT");
        assertEq(cdt.balanceOf(CDP), 100e18);
    }

    // ---- guards ----

    function test_OnlyCdp() public {
        atom.mint(address(adapter), 1e18);
        vm.expectRevert(UniswapV3SellWallRouter.NotCdp.selector);
        adapter.sellToCdt(address(atom), 1e18, 0);
    }

    /// @notice Class guard (2026-10-28): a factory-registered vault can NOT
    ///         call the custodial `sellToCdt` (it would sweep this router's
    ///         stray balance). Attacker direction: a vault wants to swap
    ///         tokens it never sent and keep the CDT.
    function test_OnlyCdp_factoryVaultCannotSweep() public {
        AlwaysFactoryVault reg = new AlwaysFactoryVault();
        vm.prank(OWNER);
        adapter.setVaultFactory(address(reg));
        atom.mint(address(adapter), 1e18); // stray balance on the router
        vm.prank(address(0xF00D)); // "registered" vault
        vm.expectRevert(UniswapV3SellWallRouter.NotCdp.selector);
        adapter.sellToCdt(address(atom), 1e18, 0);
        assertEq(atom.balanceOf(address(adapter)), 1e18, "stray balance untouched");
    }

    function test_UnconfiguredToken_Reverts() public {
        TestERC20 other = new TestERC20("X", "X", 18);
        other.mint(address(adapter), 1e18);
        vm.prank(CDP);
        vm.expectRevert(abi.encodeWithSelector(UniswapV3SellWallRouter.SellWallTokenUnconfigured.selector, address(other)));
        adapter.sellToCdt(address(other), 1e18, 0);
    }

    function test_UnsafeOracle_Reverts() public {
        oracle.setUnsafe(ATOM_DENOM, true);
        atom.mint(address(adapter), 1e18);
        vm.prank(CDP);
        vm.expectRevert(abi.encodeWithSelector(UniswapV3SellWallRouter.SellWallOracleUnsafe.selector, ATOM_DENOM));
        adapter.sellToCdt(address(atom), 1e18, 0);
    }

    function test_UnsafeCdtOracle_Reverts() public {
        oracle.setUnsafe(CDT_DENOM, true);
        atom.mint(address(adapter), 1e18);
        vm.prank(CDP);
        vm.expectRevert(abi.encodeWithSelector(UniswapV3SellWallRouter.SellWallOracleUnsafe.selector, CDT_DENOM));
        adapter.sellToCdt(address(atom), 1e18, 0);
    }

    function test_ZeroPrice_Reverts() public {
        // Oracle reports "safe" but a zero price (degenerate) must not swap blind.
        oracle.setPrice(ATOM_DENOM, 0);
        atom.mint(address(adapter), 1e18);
        vm.prank(CDP);
        vm.expectRevert(abi.encodeWithSelector(UniswapV3SellWallRouter.SellWallOracleUnsafe.selector, ATOM_DENOM));
        adapter.sellToCdt(address(atom), 1e18, 0);
    }

    function test_PathValidation_RejectsBadEndpoints() public {
        // path must start at tokenIn and end at CDT.
        vm.startPrank(OWNER);
        vm.expectRevert(UniswapV3SellWallRouter.InvalidSwapPath.selector);
        adapter.setSwapConfig(address(atom), ATOM_DENOM, _path(address(cdt), 3000, address(cdt))); // wrong start
        vm.expectRevert(UniswapV3SellWallRouter.InvalidSwapPath.selector);
        adapter.setSwapConfig(address(atom), ATOM_DENOM, _path(address(atom), 3000, address(atom))); // wrong end
        vm.stopPrank();
    }

    function test_MaxSlippageBound() public {
        vm.startPrank(OWNER);
        vm.expectRevert(abi.encodeWithSelector(UniswapV3SellWallRouter.SlippageOutOfRange.selector, 100e16));
        adapter.setMaxSlippage(100e16);
        adapter.setMaxSlippage(50e16);
        assertEq(adapter.maxSlippage(), 50e16);
        vm.stopPrank();
    }

    // ---- robustness: balance cap + sweep ----

    function test_CapsAmountInToActualBalance() public {
        // Simulate fee-on-transfer / under-send: the adapter holds only 98 though
        // the CDP passed 100. The adapter swaps 98 and prices the floor off 98.
        atom.mint(address(adapter), 98e18);
        router.setOutput(98e18);
        vm.prank(CDP);
        adapter.sellToCdt(address(atom), 100e18, 0);
        assertEq(router.lastAmountOutMinimum(), 98e18 / 10, "floor = 98 * 10% = 9.8 CDT");
        assertEq(cdt.balanceOf(CDP), 98e18);
    }

    // ---- sellToCdtFrom: permissionless, pull-based ----

    /// @notice The public variant works for ANY caller and delivers the CDT to
    ///         that caller. Asserted on BALANCES, not the return value (§7.3).
    function test_SellToCdtFrom_IsPermissionlessAndPaysCaller() public {
        address stranger = address(0xBEEF11);
        atom.mint(stranger, 100e18);
        router.setOutput(100e18);

        vm.startPrank(stranger);
        atom.approve(address(adapter), 100e18);
        uint256 out = adapter.sellToCdtFrom(address(atom), 100e18, 0);
        vm.stopPrank();

        assertEq(out, 100e18, "returns swap output");
        assertEq(cdt.balanceOf(stranger), 100e18, "CDT delivered to the CALLER, not the CDP");
        assertEq(atom.balanceOf(stranger), 0, "caller's collateral was pulled");
        assertEq(atom.allowance(address(adapter), address(router)), 0, "approval reset to 0");
    }

    /// @notice The oracle floor still binds on the public path — a caller
    ///         passing `minCdtOut = 0` gets the SAME protection as the CDP.
    ///         This is what makes the function callable from a permissionless
    ///         crank without opening a sandwich vector.
    function test_SellToCdtFrom_OracleFloorStillBinds() public {
        address stranger = address(0xBEEF12);
        atom.mint(stranger, 200e18);
        router.setOutput(9e18); // below the 10 CDT floor for a 100e18 sale

        vm.startPrank(stranger);
        atom.approve(address(adapter), 200e18);
        vm.expectRevert(); // router rejects: out < amountOutMinimum
        adapter.sellToCdtFrom(address(atom), 100e18, 0);

        router.setOutput(10e18); // exactly the floor
        adapter.sellToCdtFrom(address(atom), 100e18, 0);
        vm.stopPrank();

        assertEq(router.lastAmountOutMinimum(), 10e18, "floor applied despite minCdtOut = 0");
        assertEq(cdt.balanceOf(stranger), 10e18, "sale cleared only at the floor");
    }

    /// @notice NEGATIVE CONTROL for the reason `sellToCdt` stays `onlyCdp`.
    ///         The public variant must be unable to reach tokens the adapter is
    ///         already custodying. A residual sits in the adapter; a stranger
    ///         may swap ONLY what they supply, and the residual must survive.
    ///
    ///         If this ever goes green->red, the pull-based variant has grown
    ///         the custodial exposure that keeps `sellToCdt` permissioned.
    function test_SellToCdtFrom_CannotReachAdapterHeldBalance() public {
        // Residual parked in the adapter (fee-on-transfer remainder / donation).
        atom.mint(address(adapter), 500e18);
        assertEq(atom.balanceOf(address(adapter)), 500e18, "residual parked in the adapter");

        address thief = address(0xBEEF13);
        atom.mint(thief, 1e18);
        router.setOutput(1e18);

        vm.startPrank(thief);
        atom.approve(address(adapter), 1e18);
        adapter.sellToCdtFrom(address(atom), 1e18, 0);
        vm.stopPrank();

        assertEq(cdt.balanceOf(thief), 1e18, "thief received only their own proceeds");
        assertEq(atom.balanceOf(address(adapter)), 500e18, "residual NOT swept");
        assertEq(router.lastAmountIn(), 1e18, "adapter swapped exactly what was supplied");
    }

    /// @notice Fee-on-transfer: the caller may only sell what actually landed,
    ///         never the nominal `amountIn`. Without the measure-after-pull this
    ///         would swap 100 while only 98 arrived, eating the adapter's
    ///         residual to cover the difference.
    function test_SellToCdtFrom_MeasuresActualReceipt() public {
        FeeOnTransferERC20 fot = new FeeOnTransferERC20("FOT", "FOT", 18, 200); // 2%
        vm.prank(OWNER);
        adapter.setSwapConfig(address(fot), ATOM_DENOM, _path(address(fot), 3000, address(cdt)));

        // A residual MUST be present, otherwise `balanceOf` and `received` are
        // equal and this test passes against the unsafe balance-based variant
        // too — i.e. it would prove nothing (§7.1).
        fot.mint(address(adapter), 500e18);

        address stranger = address(0xBEEF14);
        fot.mint(stranger, 100e18);
        router.setOutput(98e18);

        vm.startPrank(stranger);
        fot.approve(address(adapter), 100e18);
        adapter.sellToCdtFrom(address(fot), 100e18, 0);
        vm.stopPrank();

        assertEq(router.lastAmountIn(), 98e18, "swapped the 98 that landed, not the 100 requested");
        assertEq(router.lastAmountOutMinimum(), 98e18 / 10, "floor priced off actual receipt");
    }

    function test_Sweep_RecoversStrayTokens() public {
        atom.mint(address(adapter), 5e18); // stray donation, no swap
        vm.prank(OWNER);
        adapter.sweep(address(atom), OWNER);
        assertEq(atom.balanceOf(OWNER), 5e18, "owner recovered stray tokens");
        assertEq(atom.balanceOf(address(adapter)), 0);
    }

    // ---- decimals (6-decimal collateral) ----

    function test_Decimals_SixDecimalCollateral() public {
        TestERC20 usdc = new TestERC20("USD Coin", "USDC", 6);
        bytes32 usdcDenom = bytes32("USDC6");
        // 6-decimal $1 token: value = amount(1e6) * price / 1e18 = USD(1e18) => price = 1e30.
        oracle.setPrice(usdcDenom, 1e30);
        vm.prank(OWNER);
        adapter.setSwapConfig(address(usdc), usdcDenom, _path(address(usdc), 500, address(cdt)));

        usdc.mint(address(adapter), 100e6); // 100 USDC
        router.setOutput(100e18);
        vm.prank(CDP);
        adapter.sellToCdt(address(usdc), 100e6, 0);

        // expectedCdt = 100e6 * 1e30 / 1e18 = 100e18; floor = 10e18.
        assertEq(router.lastAmountOutMinimum(), 10e18, "decimals-correct floor (10 CDT)");
        assertEq(cdt.balanceOf(CDP), 100e18, "100 CDT delivered");
    }
}

/// @dev Registry stub that reports every address as a factory vault.
contract AlwaysFactoryVault {
    function isFactoryVault(address) external pure returns (bool) {
        return true;
    }
}
