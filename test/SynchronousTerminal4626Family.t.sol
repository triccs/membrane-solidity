// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC4626} from "@openzeppelin/contracts/interfaces/IERC4626.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {ERC4626} from "@openzeppelin/contracts/token/ERC20/extensions/ERC4626.sol";

import {ISynchronousTerminal4626} from "../contracts/interfaces/ISynchronousTerminal4626.sol";
import {SynchronousTerminal4626} from "../contracts/vaults/SynchronousTerminal4626.sol";
import {SynchronousTerminal4626Factory} from "../contracts/vaults/SynchronousTerminal4626Factory.sol";

contract STToken is ERC20 {
    bool public taxTransfers;

    constructor() ERC20("Terminal", "TERM") {}

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function setTaxTransfers(bool enabled) external {
        taxTransfers = enabled;
    }

    function _update(address from, address to, uint256 amount) internal override {
        if (taxTransfers && from != address(0) && to != address(0) && amount != 0) {
            super._update(from, to, amount - 1);
            super._update(from, address(0), 1);
        } else {
            super._update(from, to, amount);
        }
    }
}

contract STVenue is ERC20 {
    IERC20 public immutable underlying;
    bool public lieReturns;
    bool public shortWithdraw;
    bool public zeroRedeem;
    bool public attemptReentry;
    bool public revertActions;
    bool public zeroMint;
    uint8 public viewFault;
    bool public reentryBlocked;

    constructor(IERC20 underlying_) ERC20("Inner", "INNER") {
        underlying = underlying_;
    }

    function asset() external view returns (address) {
        return address(underlying);
    }

    function configure(bool lieReturns_, bool shortWithdraw_, bool zeroRedeem_, bool attemptReentry_) external {
        lieReturns = lieReturns_;
        shortWithdraw = shortWithdraw_;
        zeroRedeem = zeroRedeem_;
        attemptReentry = attemptReentry_;
    }

    function setViewFault(uint8 fault) external {
        viewFault = fault;
    }

    function setRevertActions(bool enabled) external {
        revertActions = enabled;
    }

    function setZeroMint(bool enabled) external {
        zeroMint = enabled;
    }

    function donateShares(address to, uint256 shares) external {
        _mint(to, shares);
    }

    function deposit(uint256 assets, address receiver) external returns (uint256 shares) {
        if (revertActions) revert("action fault");
        underlying.transferFrom(msg.sender, address(this), assets);
        if (!zeroMint) _mint(receiver, assets);
        if (attemptReentry) {
            (bool ok,) = msg.sender.call(abi.encodeCall(IERC4626.deposit, (1, msg.sender)));
            reentryBlocked = !ok;
        }
        return lieReturns ? type(uint256).max : assets;
    }

    function withdraw(uint256 assets, address receiver, address owner) external returns (uint256 shares) {
        if (revertActions) revert("action fault");
        _burn(owner, assets);
        underlying.transfer(receiver, shortWithdraw ? assets - 1 : assets);
        return lieReturns ? type(uint256).max : assets;
    }

    function redeem(uint256 shares, address receiver, address owner) external returns (uint256 assets) {
        if (revertActions) revert("action fault");
        _burn(owner, shares);
        assets = zeroRedeem ? 0 : shares;
        if (assets != 0) underlying.transfer(receiver, assets);
        return lieReturns ? type(uint256).max : assets;
    }

    function maxWithdraw(address owner) external view returns (uint256) {
        _faultView();
        return zeroRedeem ? 0 : balanceOf(owner);
    }

    function maxDeposit(address) external view returns (uint256) {
        _faultView();
        return type(uint256).max;
    }

    function convertToShares(uint256 assets) external view returns (uint256) {
        _faultView();
        return assets;
    }

    function previewDeposit(uint256 assets) external view returns (uint256) {
        _faultView();
        return assets;
    }

    function previewWithdraw(uint256 assets) external view returns (uint256) {
        _faultView();
        return assets;
    }

    function previewRedeem(uint256 shares) external view returns (uint256) {
        _faultView();
        return zeroRedeem ? 0 : shares;
    }

    function _faultView() private view {
        if (viewFault == 1) revert("view fault");
        if (viewFault == 2) {
            assembly ("memory-safe") {
                for {} 1 {} {}
            }
        }
        if (viewFault == 3) {
            assembly ("memory-safe") {
                mstore(0, 1)
                return(31, 1)
            }
        }
    }
}

contract STRawDeployer {
    function deploy(
        bytes32 familyId,
        uint64 familyVersion,
        address venue,
        address terminalAsset,
        uint8 capabilities,
        bytes32 finalityProfileHash
    ) external returns (address) {
        return address(
            new SynchronousTerminal4626(
                familyId, familyVersion, venue, terminalAsset, capabilities, finalityProfileHash
            )
        );
    }
}

contract STOZVenue is ERC4626 {
    constructor(IERC20 asset_) ERC20("OZ inner", "OZI") ERC4626(asset_) {}
}

contract STWorthlessComposition {
    function enter(IERC20 asset, SynchronousTerminal4626 terminal, uint256 amount) external {
        asset.approve(address(terminal), amount);
        terminal.deposit(amount, address(this));
    }

    function redeemWorthless(SynchronousTerminal4626 terminal) external returns (uint256 received) {
        uint256 shares = terminal.balanceOf(address(this));
        if (shares == 0 || terminal.convertToAssets(shares) != 0) return 0;
        return terminal.redeem(shares, address(this), address(this));
    }
}

contract SynchronousTerminal4626FamilyTest is Test {
    bytes32 internal constant FAMILY_ID = keccak256("synchronous-terminal-test");
    uint64 internal constant FAMILY_VERSION = 1;
    address internal constant ALICE = address(0xA11CE);
    address internal constant BOB = address(0xB0B);

    STToken internal asset;
    STVenue internal venue;
    SynchronousTerminal4626Factory internal factory;
    SynchronousTerminal4626 internal terminal;

    function setUp() public {
        asset = new STToken();
        venue = new STVenue(asset);
        factory = new SynchronousTerminal4626Factory(FAMILY_ID, FAMILY_VERSION);
        terminal = SynchronousTerminal4626(factory.createTerminal(address(venue), address(asset)));
        asset.mint(ALICE, 1000e18);
        vm.prank(ALICE);
        asset.approve(address(terminal), type(uint256).max);
    }

    function test_Create2FactsMappingAndRuntimeCodehashAreCanonical() public {
        SynchronousTerminal4626Factory other = new SynchronousTerminal4626Factory(FAMILY_ID, FAMILY_VERSION);
        STVenue otherVenue = new STVenue(asset);
        address predicted = other.predictTerminal(address(otherVenue), address(asset));
        vm.prank(BOB);
        address child = other.createTerminal(address(otherVenue), address(asset));
        bytes32 configHash = other.configurationHash(address(otherVenue), address(asset));

        assertEq(child, predicted);
        assertEq(other.terminalFor(configHash), child);
        assertEq(other.terminalConfigurationHash(child), configHash);
        assertEq(other.terminalRuntimeCodehash(child), child.codehash);
        assertTrue(other.isFactoryTerminal(child));
        ISynchronousTerminal4626.Binding memory facts = SynchronousTerminal4626(child).binding();
        assertEq(facts.factory, address(other));
        assertEq(facts.intermediateAsset, address(0));
        assertEq(facts.bridgeAsset, address(0));
        assertTrue(SynchronousTerminal4626(child).conforms(facts));
    }

    function test_DuplicateForeignAndDirectLookalikeAreRejected() public {
        bytes32 configHash = terminal.configurationHash();
        vm.expectRevert(
            abi.encodeWithSelector(
                SynchronousTerminal4626Factory.TerminalAlreadyExists.selector, configHash, address(terminal)
            )
        );
        factory.createTerminal(address(venue), address(asset));

        SynchronousTerminal4626Factory foreign = new SynchronousTerminal4626Factory(FAMILY_ID, FAMILY_VERSION);
        address foreignChild = foreign.createTerminal(address(venue), address(asset));
        STRawDeployer raw = new STRawDeployer();
        address lookalike = raw.deploy(
            FAMILY_ID,
            FAMILY_VERSION,
            address(venue),
            address(asset),
            factory.capabilities(),
            factory.finalityProfileHash()
        );
        assertFalse(factory.isFactoryTerminal(foreignChild));
        assertFalse(factory.isFactoryTerminal(lookalike));
        assertTrue(foreign.isFactoryTerminal(foreignChild));
    }

    function test_AssetAndSchemaValidation() public {
        STToken wrongAsset = new STToken();
        vm.expectRevert(
            abi.encodeWithSelector(
                SynchronousTerminal4626.VenueAssetMismatch.selector, address(wrongAsset), address(asset)
            )
        );
        factory.createTerminal(address(venue), address(wrongAsset));

        vm.expectRevert(abi.encodeWithSelector(SynchronousTerminal4626.AddressHasNoCode.selector, address(0xBEEF)));
        factory.createTerminal(address(0xBEEF), address(asset));
        assertEq(terminal.intermediateAsset(), address(0));
        assertEq(terminal.bridgeAsset(), address(0));
        assertEq(terminal.capabilities(), factory.capabilities());
        assertEq(terminal.finalityProfileHash(), factory.finalityProfileHash());
    }

    function test_LyingReturnsAreIgnoredAndEveryTransferIsMeasured() public {
        venue.configure(true, false, false, false);
        _deposit(100e18);
        assertEq(terminal.authenticatedInnerShares(), 100e18);
        assertEq(venue.balanceOf(address(terminal)), 100e18);
        assertEq(asset.allowance(address(terminal), address(venue)), 0);

        vm.prank(ALICE);
        uint256 burned = terminal.withdraw(40e18, ALICE, ALICE);
        assertEq(burned, 40e18);
        assertEq(asset.balanceOf(ALICE), 940e18);
        assertEq(terminal.authenticatedInnerShares(), 60e18);
        assertEq(terminal.totalSupply(), terminal.authenticatedInnerShares());
    }

    function test_RawTerminalAndInnerShareDonationsAreInert() public {
        _deposit(100e18);
        asset.mint(address(terminal), 50e18);
        venue.donateShares(address(terminal), 70e18);

        assertEq(asset.balanceOf(address(terminal)), 50e18);
        assertEq(venue.balanceOf(address(terminal)), 170e18);
        assertEq(terminal.authenticatedInnerShares(), 100e18);
        assertEq(terminal.totalAssets(), 100e18);
        assertEq(terminal.convertToAssets(terminal.balanceOf(ALICE)), 100e18);
    }

    function test_ZeroValueFullRedemptionRetiresEveryInnerRight() public {
        _deposit(100e18);
        venue.configure(false, false, true, false);
        uint256 shares = terminal.balanceOf(ALICE);
        assertEq(terminal.convertToAssets(shares), 0);

        vm.prank(ALICE);
        uint256 received = terminal.redeem(shares, ALICE, ALICE);
        assertEq(received, 0);
        assertEq(terminal.totalSupply(), 0);
        assertEq(terminal.authenticatedInnerShares(), 0);
        assertEq(venue.balanceOf(address(terminal)), 0);
    }

    function test_ShortWithdrawRevertsAndRollsBackEveryStateDelta() public {
        _deposit(100e18);
        venue.configure(false, true, false, false);
        uint256 aliceAssets = asset.balanceOf(ALICE);
        uint256 outerShares = terminal.balanceOf(ALICE);
        uint256 innerShares = venue.balanceOf(address(terminal));

        vm.prank(ALICE);
        vm.expectRevert();
        terminal.withdraw(40e18, ALICE, ALICE);
        assertEq(asset.balanceOf(ALICE), aliceAssets);
        assertEq(terminal.balanceOf(ALICE), outerShares);
        assertEq(venue.balanceOf(address(terminal)), innerShares);
        assertEq(terminal.authenticatedInnerShares(), innerShares);

        venue.configure(false, false, false, false);
        venue.setRevertActions(true);
        vm.prank(ALICE);
        vm.expectRevert();
        terminal.withdraw(40e18, ALICE, ALICE);
        assertEq(asset.balanceOf(ALICE), aliceAssets);
        assertEq(terminal.balanceOf(ALICE), outerShares);
        assertEq(venue.balanceOf(address(terminal)), innerShares);
    }

    function test_SplitWithdrawThenFullRedeemConservesAllRightsAndAssets() public {
        _deposit(101e18);
        vm.prank(ALICE);
        terminal.withdraw(30e18, BOB, ALICE);
        uint256 remaining = terminal.balanceOf(ALICE);
        vm.prank(ALICE);
        terminal.redeem(remaining, BOB, ALICE);

        assertEq(asset.balanceOf(BOB), 101e18);
        assertEq(terminal.totalSupply(), 0);
        assertEq(terminal.authenticatedInnerShares(), 0);
        assertEq(venue.balanceOf(address(terminal)), 0);
    }

    function test_RevertingAndGasGriefViewsCloseIssuanceAndLiquidityButNotRights() public {
        _deposit(100e18);
        STWorthlessComposition composition = new STWorthlessComposition();
        asset.mint(address(composition), 10e18);
        composition.enter(asset, terminal, 10e18);
        venue.setViewFault(1);
        venue.configure(false, false, true, false);
        vm.expectRevert(SynchronousTerminal4626.AuthenticatedValueUnavailable.selector);
        terminal.totalAssets();
        vm.expectRevert(SynchronousTerminal4626.AuthenticatedValueUnavailable.selector);
        terminal.convertToAssets(1);
        vm.expectRevert(SynchronousTerminal4626.AuthenticatedValueUnavailable.selector);
        terminal.convertToShares(1);
        vm.expectRevert(SynchronousTerminal4626.AuthenticatedValueUnavailable.selector);
        terminal.previewDeposit(1);
        vm.expectRevert(SynchronousTerminal4626.AuthenticatedValueUnavailable.selector);
        terminal.previewWithdraw(1);
        assertEq(terminal.maxDeposit(ALICE), 0);
        assertEq(terminal.maxWithdraw(ALICE), 0);
        uint256 totalBefore = terminal.totalSupply();
        uint256 authenticatedBefore = terminal.authenticatedInnerShares();
        uint256 innerBefore = venue.balanceOf(address(terminal));
        vm.expectRevert(SynchronousTerminal4626.AuthenticatedValueUnavailable.selector);
        composition.redeemWorthless(terminal);
        assertEq(terminal.balanceOf(address(composition)), 10e18);
        assertEq(terminal.totalSupply(), totalBefore);
        assertEq(terminal.authenticatedInnerShares(), authenticatedBefore);
        assertEq(venue.balanceOf(address(terminal)), innerBefore);
        venue.setViewFault(2);
        vm.expectRevert(SynchronousTerminal4626.AuthenticatedValueUnavailable.selector);
        terminal.totalAssets();
        assertEq(terminal.maxDeposit(ALICE), 0);
        assertEq(terminal.maxWithdraw(ALICE), 0);
        assertEq(terminal.maxRedeem(ALICE), 100e18);
        venue.setViewFault(3);
        vm.expectRevert(SynchronousTerminal4626.AuthenticatedValueUnavailable.selector);
        terminal.totalAssets();
        assertEq(terminal.maxDeposit(ALICE), 0);
        assertEq(terminal.maxWithdraw(ALICE), 0);
    }

    function test_ReentrancyIsBlockedAllowanceClearsAndTaxedIngressReverts() public {
        venue.configure(false, false, false, true);
        _deposit(100e18);
        assertTrue(venue.reentryBlocked());
        assertEq(asset.allowance(address(terminal), address(venue)), 0);

        asset.setTaxTransfers(true);
        vm.prank(ALICE);
        vm.expectRevert(
            abi.encodeWithSelector(SynchronousTerminal4626.InvalidTerminalAssetDelta.selector, 10e18, 10e18 - 1)
        );
        terminal.deposit(10e18, ALICE);
        assertEq(terminal.authenticatedInnerShares(), 100e18);

        asset.setTaxTransfers(false);
        venue.configure(false, false, false, false);
        venue.setZeroMint(true);
        uint256 aliceBefore = asset.balanceOf(ALICE);
        uint256 venueBefore = asset.balanceOf(address(venue));
        vm.prank(ALICE);
        vm.expectRevert();
        terminal.deposit(10e18, ALICE);
        assertEq(asset.balanceOf(ALICE), aliceBefore);
        assertEq(asset.balanceOf(address(venue)), venueBefore);
        assertEq(terminal.authenticatedInnerShares(), 100e18);
    }

    function test_ColdDirectViewAndWithdrawGasCharacterization() public {
        _deposit(100e18);
        vm.cool(address(terminal));
        vm.cool(address(venue));
        vm.cool(address(asset));
        uint256 gasBefore = gasleft();
        uint256 available = terminal.maxWithdraw(ALICE);
        uint256 viewGas = gasBefore - gasleft();

        vm.cool(address(terminal));
        vm.cool(address(venue));
        vm.cool(address(asset));
        vm.prank(ALICE);
        gasBefore = gasleft();
        terminal.withdraw(40e18, BOB, ALICE);
        uint256 withdrawGas = gasBefore - gasleft();

        emit log_named_uint("cold terminal.maxWithdraw gas", viewGas);
        emit log_named_uint("cold terminal.withdraw gas", withdrawGas);
        assertEq(available, 100e18);
        assertEq(asset.balanceOf(BOB), 40e18);
        assertLe(viewGas, 40_000);
        assertLe(withdrawGas, 200_000);
        assertEq(terminal.totalSupply(), terminal.authenticatedInnerShares());
    }

    function test_TwoDepositorsOZVenueDonationRoundingPreservesOneToOneRights() public {
        STOZVenue ozVenue = new STOZVenue(asset);
        SynchronousTerminal4626 rounded =
            SynchronousTerminal4626(factory.createTerminal(address(ozVenue), address(asset)));
        asset.mint(BOB, 2);
        vm.prank(ALICE);
        asset.approve(address(rounded), 2);
        vm.prank(BOB);
        asset.approve(address(rounded), 2);

        uint256 alicePreview = rounded.previewDeposit(2);
        vm.prank(ALICE);
        uint256 aliceShares = rounded.deposit(2, ALICE);
        asset.mint(address(ozVenue), 1);
        uint256 bobPreview = rounded.previewDeposit(2);
        vm.prank(BOB);
        uint256 bobShares = rounded.deposit(2, BOB);

        assertLe(alicePreview, aliceShares);
        assertLe(bobPreview, bobShares);
        assertEq(aliceShares, 2);
        assertEq(bobShares, 1);
        assertEq(rounded.totalSupply(), 3);
        assertEq(rounded.authenticatedInnerShares(), 3);
        assertEq(ozVenue.balanceOf(address(rounded)), 3);

        uint256 previewBurn = rounded.previewWithdraw(1);
        uint256 aliceBeforeExit = asset.balanceOf(ALICE);
        vm.prank(ALICE);
        uint256 actualBurned = rounded.withdraw(1, ALICE, ALICE);
        assertGe(previewBurn, actualBurned);
        uint256 aliceRemaining = rounded.balanceOf(ALICE);
        vm.prank(ALICE);
        uint256 aliceRedeemed = rounded.redeem(aliceRemaining, ALICE, ALICE);
        uint256 bobBeforeExit = asset.balanceOf(BOB);
        vm.prank(BOB);
        uint256 bobReceived = rounded.redeem(bobShares, BOB, BOB);

        assertEq(asset.balanceOf(ALICE) - aliceBeforeExit, 1 + aliceRedeemed);
        assertEq(asset.balanceOf(BOB) - bobBeforeExit, bobReceived);
        assertEq(1 + aliceRedeemed + bobReceived + ozVenue.totalAssets(), 5);
        assertEq(rounded.totalSupply(), 0);
        assertEq(rounded.authenticatedInnerShares(), 0);
        assertEq(ozVenue.balanceOf(address(rounded)), 0);
    }

    function test_NontransferableNoApprovalAndNoForbiddenControlSurface() public {
        _deposit(10e18);
        vm.startPrank(ALICE);
        vm.expectRevert(SynchronousTerminal4626.SharesNotTransferable.selector);
        terminal.transfer(BOB, 1);
        vm.expectRevert(SynchronousTerminal4626.SharesNotTransferable.selector);
        terminal.approve(BOB, 1);
        vm.expectRevert(SynchronousTerminal4626.SharesNotTransferable.selector);
        terminal.transferFrom(ALICE, BOB, 1);
        vm.stopPrank();

        assertFalse(_callExists(address(terminal), "owner()"));
        assertFalse(_callExists(address(terminal), "admin()"));
        assertFalse(_callExists(address(terminal), "initialize()"));
        assertFalse(_callExists(address(terminal), "upgradeTo(address)"));
        assertFalse(_callExists(address(terminal), "execute(address,bytes)"));
        assertEq(IERC4626.deposit.selector, bytes4(keccak256("deposit(uint256,address)")));
        assertEq(IERC4626.withdraw.selector, bytes4(keccak256("withdraw(uint256,address,address)")));
        assertEq(IERC4626.redeem.selector, bytes4(keccak256("redeem(uint256,address,address)")));
    }

    function _deposit(uint256 amount) private {
        vm.prank(ALICE);
        terminal.deposit(amount, ALICE);
        assertEq(terminal.totalSupply(), terminal.authenticatedInnerShares());
    }

    function _callExists(address target, string memory signature) private returns (bool) {
        (bool ok,) = target.call(abi.encodeWithSignature(signature, address(0), bytes("")));
        return ok;
    }
}
