// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";

import {CuratorRegistry} from "../../contracts/CuratorRegistry.sol";
import {CuratorAllocator} from "../../contracts/CuratorAllocator.sol";
import {CuratorVault} from "../../contracts/vaults/CuratorVault.sol";
import {CuratorVaultFactory} from "../../contracts/CuratorVaultFactory.sol";
import {RedemptionEngine} from "../../contracts/RedemptionEngine.sol";
import {Mintable, DrawSeam, RevDistSink} from "../RedemptionEngineIntegration.t.sol";
import {
    AllowAllCuratorVaultAdmission,
    AllowAllDeploymentVaultProvenance,
    deployCuratorVaultFactory
} from "../mocks/MockDeploymentVaultProvenance.sol";

/// @dev External ERC-4626 venue double with independent NAV and custody.
///      Kept here because the R22 regression imports MarkableVenue. A curator
///      can choose a venue whose reported conversion value falls without a
///      token transfer; this remains the historical R15 attack capability.
contract MarkableVenue is ERC20 {
    IERC20 public immutable underlying;
    uint256 public lentOut;
    uint256 public writeDown;

    constructor(IERC20 u) ERC20("venue", "venue") {
        underlying = u;
    }

    function asset() external view returns (address) {
        return address(underlying);
    }

    function totalAssets() public view returns (uint256) {
        uint256 gross = underlying.balanceOf(address(this)) + lentOut;
        return gross > writeDown ? gross - writeDown : 0;
    }

    /// @notice Mark the venue's book DOWN by `amount` without moving a token.
    ///         A hostile or simply broken venue; the vault cannot tell which.
    function markDown(uint256 amount) external {
        writeDown += amount;
    }

    function convertToAssets(uint256 shares) public view returns (uint256) {
        uint256 ts = totalSupply();
        if (ts == 0) return shares;
        return (shares * totalAssets()) / ts;
    }

    function convertToShares(uint256 assets) public view returns (uint256) {
        uint256 ta = totalAssets();
        if (ta == 0 || totalSupply() == 0) return assets;
        return (assets * totalSupply()) / ta;
    }

    function maxWithdraw(address owner) external view returns (uint256) {
        uint256 held = convertToAssets(balanceOf(owner));
        uint256 real = underlying.balanceOf(address(this));
        return held < real ? held : real;
    }

    function deposit(uint256 assets, address receiver) external returns (uint256 shares) {
        shares = convertToShares(assets);
        underlying.transferFrom(msg.sender, address(this), assets);
        _mint(receiver, shares);
    }

    function withdraw(uint256 assets, address receiver, address owner) external returns (uint256 shares) {
        uint256 ta = totalAssets();
        shares = totalSupply() == 0 || ta == 0 ? assets : (assets * totalSupply() + ta - 1) / ta;
        if (shares > balanceOf(owner)) shares = balanceOf(owner);
        _burn(owner, shares);
        underlying.transfer(receiver, assets);
    }

    function accrueYield(uint256 amount) external {
        underlying.transferFrom(msg.sender, address(this), amount);
    }
}

/// @title R15 — legacy payment-observability regression
/// @notice Historical R15 divided trailing payments by curator-controlled spot
///         NAV, allowing a venue markdown or capital exit to inflate rank.
///         Protocol-tracked principal replaced that self-reported denominator.
///         Current ordinary rank instead uses authenticated realized venue
///         yield over integrated live Carry exposure; declarations cap the
///         observed rate and remain APR obligations, rather than setting rank.
///
///         The markdown and exit tests in historical baseline b20f62e2 assumed
///         declarations instantly set the queue key. They were retired when
///         replaced by [R15ObservedExposure.t.sol](./R15ObservedExposure.t.sol), which first
///         establishes positive, uncapped observed performance using a real
///         CDP draw and authenticated partial venue withdrawal, then tests NAV
///         markdown and ordinary exit at the same timestamp. Those replacements
///         require an unchanged numerator, exposure-time denominator, and rate.
///
///         This legacy fixture retains the separate payment-observability
///         detector. Its recordPayment call exercises the mocked legacy family;
///         it does not establish authenticated observed performance. MarkableVenue
///         remains available to the independent R22 regression.
contract R15TrackedAumTest is Test {
    CuratorRegistry internal registry;
    CuratorAllocator internal allocator;
    RedemptionEngine internal engine;
    CuratorVaultFactory internal factory;
    CuratorVault internal vault;

    Mintable internal cdt;
    Mintable internal usdc;
    MarkableVenue internal venue;
    DrawSeam internal draw;
    RevDistSink internal revdist;

    address internal constant OWNER = address(0xA11CE);
    address internal constant GOV = address(0xB0B);
    address internal constant CURATOR = address(0xC0FFEE);
    /// @dev The vault's OWN MetaMorpho-style reallocation role (`setIsAllocator`
    ///      / `setSupplyQueue`). Renamed from `ALLOCATOR` to keep it visibly
    ///      distinct from the `CuratorAllocator` protocol organ above — the two
    ///      are unrelated, and conflating them is exactly the confusion the
    ///      organ's NatSpec warns about.
    address internal constant VAULT_ALLOCATOR = address(0xA110C);
    address internal constant BONDER = address(0xB0FDE);
    address internal constant DEPOSITOR = address(0xD3903);

    uint256 internal constant TL = 1 days;
    uint256 internal constant BOND = 200_000e18;

    function setUp() public {
        vm.warp(30 days);
        cdt = new Mintable("CDT");
        usdc = new Mintable("USDC");
        revdist = new RevDistSink();
        draw = new DrawSeam(cdt, usdc);

        factory = deployCuratorVaultFactory(address(new AllowAllDeploymentVaultProvenance()));
        registry = new CuratorRegistry(OWNER, GOV, IERC20(address(cdt)));
        engine = new RedemptionEngine(address(registry), address(cdt), address(usdc), address(usdc));
        // T3/R15: the tracked-AUM ledger's SOLE writer. Deploy order is
        // registry -> allocator -> initialize; the allocator only needs the
        // registry's address, which exists as soon as its constructor returns.
        allocator = new CuratorAllocator(registry, address(cdt), address(usdc));
        vm.startPrank(OWNER);
        registry.initialize(
            address(revdist), address(new AllowAllCuratorVaultAdmission()), address(engine), address(allocator)
        );
        registry.setTransmuter(address(draw));
        registry.setServedAssetDenom(bytes32("USDC"));
        vm.stopPrank();

        CuratorVault.CoreParams memory p = CuratorVault.CoreParams({
            owner: OWNER,
            asset: address(usdc),
            name: "cvUSDC",
            symbol: "cvUSDC",
            cdt: address(cdt),
            registry: address(registry),
            drawTracker: address(draw),
            revenueDistributor: address(revdist),
            timelock: TL,
            bufferTargetWad: 0
        });
        vault = CuratorVault(factory.createCuratorVault(p, bytes32("r15")));

        venue = new MarkableVenue(IERC20(address(usdc)));
        vm.startPrank(OWNER);
        vault.setCurator(CURATOR);
        vault.setIsAllocator(VAULT_ALLOCATOR, true);
        vm.stopPrank();
        vm.prank(CURATOR);
        vault.acceptCurator();
        vm.prank(CURATOR);
        vault.submitCap(address(venue), 100_000_000e18);
        vm.warp(block.timestamp + TL);
        vault.acceptCap(address(venue));
        address[] memory q = new address[](1);
        q[0] = address(venue);
        vm.prank(VAULT_ALLOCATOR);
        vault.setSupplyQueue(q);

        registry.list(address(vault));
        cdt.mint(BONDER, BOND);
        vm.startPrank(BONDER);
        cdt.approve(address(registry), BOND);
        registry.postBond(address(vault), BOND);
        vm.stopPrank();

        usdc.mint(DEPOSITOR, 10_000_000e18);
    }

    // =================================================================
    // R15-3 — actual payments cannot manufacture rank
    // =================================================================

    /// @notice Legacy payment records remain cumulative observability. With
    ///         no authenticated venue observations, declaration, live exposure,
    ///         or phi override, recording a payment cannot create a queue rank.
    function test_R15_RecordPaymentCannotManufactureRank() public {
        vm.prank(address(vault));
        registry.recordPayment(address(vault), 1000e18);

        assertEq(registry.bucketOf(address(vault)), 0, "R15: payment history manufactured a declared-rate bucket");
        assertEq(registry.declaredRate(address(vault)), 0, "R15: payment history manufactured a declared rate");
        assertEq(registry.totalPayments(address(vault)), 1000e18, "actual payment still observable");
    }
}
