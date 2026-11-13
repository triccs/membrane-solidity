// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

import {MembraneAccessControl} from "./lib/AccessControl.sol";
import {MembraneMath} from "./lib/Math.sol";
import {ISellWallRouter} from "./interfaces/ISellWallRouter.sol";

/// @title  IOracleMin
/// @notice Minimal slice of the Membrane Oracle the adapter reads for a
///         manipulation-resistant (median-route V3 TWAP) USD price. Identical
///         signature to the `IOracleMin` the CDP consumes.
interface IOracleMin {
    function getPrice(bytes32 asset) external view returns (uint256 price, uint256 timestamp);
    function isPriceSafe(bytes32 asset) external view returns (bool);
}

/// @title  ISwapRouter
/// @notice Minimal Uniswap V3 SwapRouter surface (periphery is not vendored in
///         this repo, so we declare only what we call). `path` is the standard
///         V3 encoded path: `tokenIn | fee(3) | [mid | fee(3) |] tokenOut`.
/// @dev    IMPORTANT — this matches the ORIGINAL Uniswap V3 `SwapRouter`
///         (`0xE592427A0AEce92De3Edee1F18E0157C05861564` on most chains), which
///         INCLUDES the `deadline` field. The newer `SwapRouter02`
///         (`0x68b3465833fb72A70ecDF485E0e4C7bD8665Fc45`) DROPPED `deadline` from
///         `ExactInputParams`; wiring this adapter to SwapRouter02 would
///         mis-encode the call. Wire `swapRouter` to the deadline-bearing v1
///         router, or remove `deadline` here (and at the call site) for 02.
interface ISwapRouter {
    struct ExactInputParams {
        bytes path;
        address recipient;
        uint256 deadline;
        uint256 amountIn;
        uint256 amountOutMinimum;
    }

    function exactInput(ExactInputParams calldata params) external payable returns (uint256 amountOut);
}

/// @title  IVaultRegistryMin
/// @notice Minimal DeploymentVaultFactory registry surface (in-repo).
interface IVaultRegistryMin {
    function isFactoryVault(address vault) external view returns (bool);
}

/// @title  UniswapV3SellWallRouter
/// @notice Concrete `ISellWallRouter` backing the CDP liquidation sell wall:
///         swaps seized collateral into CDT on Uniswap V3. The CDP transfers the
///         collateral here, then calls `sellToCdt`; the V3 SwapRouter swaps and
///         delivers the CDT straight to the CDP (the caller), which burns it
///         against the debt.
/// @dev    PORT NOTE: net-new. Mirrors the Rust sell wall
///         (`Collateral::AuthorizedSellCollateral` → chain_proxy `ExecuteSwaps`).
///
///         SLIPPAGE: the CDP/engine pass `minCdtOut = 0`, so THIS contract is the
///         sole slippage-enforcement point. It bounds output against the Oracle's
///         median-route V3 TWAP (not a manipulable spot price). The default bound
///         is intentionally LOOSE (90%): reaching the sell wall means the premium
///         LiqQueue could not place the collateral, so any open-market recovery
///         beats bad debt — the TWAP floor only blocks a near-total loss. Owner
///         may tune `maxSlippage` within `[0, 99%]`.
contract UniswapV3SellWallRouter is MembraneAccessControl, ReentrancyGuard, ISellWallRouter {
    using SafeERC20 for IERC20;

    /// @notice Per-`tokenIn` swap config: the oracle denom (for the price
    ///         reference) and the V3 encoded swap path ending in CDT.
    struct SwapConfig {
        bytes32 denom;
        bytes path;
        bool exists;
    }

    /// @notice Default + maximum slippage bound (DECIMAL_FRACTIONAL units).
    uint256 internal constant DEFAULT_MAX_SLIPPAGE = 90e16; // 90%
    uint256 internal constant MAX_MAX_SLIPPAGE = 99e16; // a 100% bound = no protection

    /// @notice Uniswap V3 SwapRouter.
    address public swapRouter;
    /// @notice Price oracle (median-route V3 TWAP).
    IOracleMin public oracle;
    /// @notice The only authorized caller (the CDP).
    address public cdp;
    /// @notice DeploymentVaultFactory (§11.8.6): factory-registered vaults
    ///         may also sell (reward-token compounding). Zero ⇒ disabled.
    address public vaultFactory;
    /// @notice CDT's oracle denom + ERC20 (the swap's terminal token).
    bytes32 public cdtDenom;
    address public cdt;
    /// @notice Max accepted slippage vs the oracle TWAP, DECIMAL_FRACTIONAL units.
    uint256 public maxSlippage;

    mapping(address => SwapConfig) public swapConfig;

    error NotCdp();
    error UnknownConfigField(bytes32 fieldId);
    error SellWallTokenUnconfigured(address tokenIn);
    error SellWallOracleUnsafe(bytes32 denom);
    error SlippageOutOfRange(uint256 value);
    error InvalidSwapPath();

    event SwapRouterUpdated(address indexed previous, address indexed current);
    event OracleUpdated(address indexed previous, address indexed current);
    event CdpUpdated(address indexed previous, address indexed current);
    event CdtUpdated(bytes32 denom, address token);
    event MaxSlippageUpdated(uint256 previous, uint256 current);
    event SwapConfigSet(address indexed tokenIn, bytes32 denom, bytes path);
    event SwapConfigRemoved(address indexed tokenIn);
    event SellExecuted(address indexed tokenIn, uint256 amountIn, uint256 cdtOut, uint256 minOut);
    event VaultFactoryUpdated(address indexed previous, address indexed current);

    /// @dev CDP, or a DeploymentVaultFactory-registered vault (§11.8.6).
    ///      Vault sells reuse the same oracle-floor bound; the surface adds
    ///      no fee-bypass or price authority — worst case a vault dumps its
    ///      OWN reward tokens at the oracle-floored price (only 10% of oracle
    ///      value at the 90% default — a vault caller must pass its own
    ///      floor; DeploymentVaultBase.compoundRewards now sells through
    ///      `sellToCdtFrom` with one).
    modifier onlyCdp() {
        if (msg.sender != cdp) {
            address f = vaultFactory;
            if (f == address(0) || !IVaultRegistryMin(f).isFactoryVault(msg.sender)) {
                revert NotCdp();
            }
        }
        _;
    }

    constructor(
        address owner_,
        address governance_,
        address cdp_,
        address oracle_,
        address swapRouter_,
        bytes32 cdtDenom_,
        address cdt_
    ) {
        _initAccessControl(owner_, governance_);
        if (cdp_ == address(0) || oracle_ == address(0) || swapRouter_ == address(0) || cdt_ == address(0)) {
            revert ZeroAddress();
        }
        cdp = cdp_;
        oracle = IOracleMin(oracle_);
        swapRouter = swapRouter_;
        cdtDenom = cdtDenom_;
        cdt = cdt_;
        maxSlippage = DEFAULT_MAX_SLIPPAGE;
    }

    // -----------------------------------------------------------------
    // Sell wall (ISellWallRouter)
    // -----------------------------------------------------------------

    /// @inheritdoc ISellWallRouter
    /// @dev The CDP has already transferred `amountIn` of `tokenIn` to this
    ///      contract. We bound output at `max(minCdtOut, oracleFloor)` and route
    ///      the CDT to `msg.sender` (the CDP). `minCdtOut` is 0 in practice; the
    ///      oracle floor is the real protection.
    function sellToCdt(address tokenIn, uint256 amountIn, uint256 minCdtOut)
        external
        onlyCdp
        nonReentrant
        returns (uint256 cdtOut)
    {
        // Swap only what we actually hold: tolerates a fee-on-transfer `tokenIn`
        // (we received < amountIn) without a hard revert that would brick the
        // sell wall, and caps at `amountIn` so a stray donation isn't swapped.
        uint256 bal = IERC20(tokenIn).balanceOf(address(this));
        if (amountIn > bal) amountIn = bal;
        if (amountIn == 0) return 0;

        cdtOut = _sellHeldToCdt(tokenIn, amountIn, minCdtOut, msg.sender);
    }

    /// @notice PERMISSIONLESS collateral→CDT conversion. Pulls `amountIn` of
    ///         `tokenIn` from the caller, swaps it under the SAME oracle floor
    ///         as the sell wall, and returns the CDT to the caller.
    ///
    /// @dev    WHY THIS IS SAFE TO BE PUBLIC WHILE `sellToCdt` IS NOT.
    ///         `sellToCdt` swaps this contract's OWN balance and pays
    ///         `msg.sender`. That is sound only because the CDP pushes the
    ///         collateral and calls in the SAME transaction (`Cdp.sol:3836-3837`),
    ///         so the caller is the rightful owner by construction. Opening that
    ///         function would let anyone sweep residual balances — fee-on-transfer
    ///         remainders and the stray donations its own balance-cap
    ///         contemplates — and keep the proceeds.
    ///
    ///         This variant deletes the custodial surface: it swaps only what the
    ///         caller just supplied, so there is nothing to steal. It is
    ///         therefore STRICTLY SAFER than the vault path `onlyCdp` already
    ///         permits, whose NatSpec accepts the threat model — "worst case a
    ///         vault dumps its OWN reward tokens at the oracle-floored price".
    ///         Here it is provably the caller's own token.
    ///
    ///         The oracle floor is NOT bypassable: `effMin = max(minCdtOut,
    ///         floor)`. But that floor is only `1 - maxSlippage` of oracle value
    ///         — 10% at the 90% default, which is sized for the liquidation sell
    ///         wall (owner ruling 2026-10-28, board Q26-V1). A caller passing 0
    ///         is therefore sandwichable down to ~10% of oracle value. A
    ///         permissionless crank MUST pass its own tight floor (e.g.
    ///         `expectedCdtFor` less a small bps tolerance), never 0.
    /// @param  tokenIn    token to sell (must be `setSwapConfig`-wired)
    /// @param  amountIn   amount pulled from `msg.sender`
    /// @param  minCdtOut  caller's own floor; can only TIGHTEN the oracle floor
    /// @return cdtOut     CDT delivered to `msg.sender`
    function sellToCdtFrom(address tokenIn, uint256 amountIn, uint256 minCdtOut)
        external
        nonReentrant
        returns (uint256 cdtOut)
    {
        if (amountIn == 0) return 0;
        // Pull FIRST, then measure what actually landed, so a fee-on-transfer
        // token cannot let the caller swap more than they delivered.
        uint256 pre = IERC20(tokenIn).balanceOf(address(this));
        IERC20(tokenIn).safeTransferFrom(msg.sender, address(this), amountIn);
        uint256 received = IERC20(tokenIn).balanceOf(address(this)) - pre;
        if (received == 0) return 0;

        cdtOut = _sellHeldToCdt(tokenIn, received, minCdtOut, msg.sender);
    }

    /// @notice Oracle-priced value of `amountIn` of `tokenIn`, in CDT units.
    ///         The same quantity `_sellHeldToCdt` prices its floor against.
    /// @dev    Exposed so a caller can compute its OWN `minCdtOut` without
    ///         wiring a second oracle. A liquidation-bidding vault needs this:
    ///         it wins collateral at a premium `P` and MUST NOT sell below
    ///         `value/(1+P)`, or the fill destroys value. Reverts on an unsafe
    ///         price rather than returning a stale number, so a caller cannot
    ///         accidentally build a floor on a price this contract would itself
    ///         refuse to trade at.
    function expectedCdtFor(address tokenIn, uint256 amountIn) external view returns (uint256) {
        SwapConfig storage cfg = swapConfig[tokenIn];
        if (!cfg.exists) revert SellWallTokenUnconfigured(tokenIn);
        if (!oracle.isPriceSafe(cfg.denom)) revert SellWallOracleUnsafe(cfg.denom);
        if (!oracle.isPriceSafe(cdtDenom)) revert SellWallOracleUnsafe(cdtDenom);
        (uint256 priceIn,) = oracle.getPrice(cfg.denom);
        (uint256 priceCdt,) = oracle.getPrice(cdtDenom);
        if (priceIn == 0 || priceCdt == 0) revert SellWallOracleUnsafe(priceIn == 0 ? cfg.denom : cdtDenom);
        return MembraneMath.mulRatio(amountIn, priceIn, priceCdt);
    }

    /// @dev Shared body: oracle floor + V3 exactInput. `amountIn` MUST already be
    ///      held by this contract and attributable to `recipient`. One
    ///      implementation on purpose — duplicated slippage logic is precisely
    ///      the kind that drifts apart between call sites.
    function _sellHeldToCdt(address tokenIn, uint256 amountIn, uint256 minCdtOut, address recipient)
        internal
        returns (uint256 cdtOut)
    {
        SwapConfig storage cfg = swapConfig[tokenIn];
        if (!cfg.exists) revert SellWallTokenUnconfigured(tokenIn);

        // Price both legs off the manipulation-resistant oracle. Refuse to dump
        // at an unknown price (reverts the sell-wall step → position falls to the
        // bad-debt cascade — an accepted edge when the oracle is unsafe).
        if (!oracle.isPriceSafe(cfg.denom)) revert SellWallOracleUnsafe(cfg.denom);
        if (!oracle.isPriceSafe(cdtDenom)) revert SellWallOracleUnsafe(cdtDenom);
        (uint256 priceIn,) = oracle.getPrice(cfg.denom);
        (uint256 priceCdt,) = oracle.getPrice(cdtDenom);
        if (priceIn == 0 || priceCdt == 0) revert SellWallOracleUnsafe(priceIn == 0 ? cfg.denom : cdtDenom);

        // expectedCdt (CDT native units): the oracle prices already encode each
        // token's decimals, so amountIn * priceIn / priceCdt yields CDT directly
        // (same identity as CdpInternal.collateralValue).
        uint256 expectedCdt = MembraneMath.mulRatio(amountIn, priceIn, priceCdt);
        uint256 floor =
            MembraneMath.mulRatio(expectedCdt, MembraneMath.DECIMAL_FRACTIONAL - maxSlippage, MembraneMath.DECIMAL_FRACTIONAL);
        uint256 effMin = minCdtOut > floor ? minCdtOut : floor;

        IERC20(tokenIn).forceApprove(swapRouter, amountIn);
        cdtOut = ISwapRouter(swapRouter).exactInput(
            ISwapRouter.ExactInputParams({
                path: cfg.path,
                recipient: recipient,
                deadline: block.timestamp,
                amountIn: amountIn,
                amountOutMinimum: effMin
            })
        );
        // Clear any residual allowance (exactInput should consume it all).
        IERC20(tokenIn).forceApprove(swapRouter, 0);

        emit SellExecuted(tokenIn, amountIn, cdtOut, effMin);
    }

    // -----------------------------------------------------------------
    // Owner configuration
    // -----------------------------------------------------------------

    function setSwapRouter(address router) external onlyOwner {
        if (router == address(0)) revert ZeroAddress();
        emit SwapRouterUpdated(swapRouter, router);
        swapRouter = router;
    }

    /// @notice Wire the DeploymentVaultFactory so factory vaults may sell
    ///         reward tokens (§11.8.6). Zero disables the vault surface.
    function setVaultFactory(address factory_) external onlyOwner {
        emit VaultFactoryUpdated(vaultFactory, factory_);
        vaultFactory = factory_;
    }

    function setOracle(address oracle_) external onlyOwner {
        if (oracle_ == address(0)) revert ZeroAddress();
        emit OracleUpdated(address(oracle), oracle_);
        oracle = IOracleMin(oracle_);
    }

    function setCdp(address cdp_) external onlyOwner {
        if (cdp_ == address(0)) revert ZeroAddress();
        emit CdpUpdated(cdp, cdp_);
        cdp = cdp_;
    }

    function setCdt(bytes32 denom, address token) external onlyOwner {
        if (token == address(0)) revert ZeroAddress();
        cdtDenom = denom;
        cdt = token;
        emit CdtUpdated(denom, token);
    }

    function setMaxSlippage(uint256 value) external onlyOwner {
        if (value > MAX_MAX_SLIPPAGE) revert SlippageOutOfRange(value);
        emit MaxSlippageUpdated(maxSlippage, value);
        maxSlippage = value;
    }

    /// @notice Register the swap for `tokenIn`: its oracle `denom` and the V3
    ///         encoded `path`. The path MUST start at `tokenIn` and terminate at
    ///         the CDT ERC20, and be well-formed (20 + n*23 bytes).
    function setSwapConfig(address tokenIn, bytes32 denom, bytes calldata path) external onlyOwner {
        if (tokenIn == address(0)) revert ZeroAddress();
        _validatePath(tokenIn, path);
        swapConfig[tokenIn] = SwapConfig({denom: denom, path: path, exists: true});
        emit SwapConfigSet(tokenIn, denom, path);
    }

    function removeSwapConfig(address tokenIn) external onlyOwner {
        delete swapConfig[tokenIn];
        emit SwapConfigRemoved(tokenIn);
    }

    /// @notice Recover tokens accidentally sent to this adapter. The adapter
    ///         holds no funds between calls (each swap is atomic), so this only
    ///         rescues stray transfers/donations. Owner-gated.
    function sweep(address token, address to) external onlyOwner {
        if (to == address(0)) revert ZeroAddress();
        IERC20(token).safeTransfer(to, IERC20(token).balanceOf(address(this)));
    }

    /// @dev No timelocked config fields — all configuration is via the direct
    ///      owner setters above, so the timelock path is unused.
    function _applyConfigChange(bytes32 fieldId, bytes memory) internal pure override {
        revert UnknownConfigField(fieldId);
    }

    /// @dev A V3 path is `tokenIn | fee(3) | token | ... | tokenOut`, i.e.
    ///      20 + 23*hops bytes, with `hops >= 1`. Validate the structure and the
    ///      two endpoints (first 20 bytes == tokenIn, last 20 bytes == CDT).
    function _validatePath(address tokenIn, bytes calldata path) internal view {
        uint256 len = path.length;
        if (len < 43 || (len - 20) % 23 != 0) revert InvalidSwapPath();
        if (address(bytes20(path[:20])) != tokenIn) revert InvalidSwapPath();
        if (address(bytes20(path[len - 20:])) != cdt) revert InvalidSwapPath();
    }
}
