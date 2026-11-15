// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ERC4626} from "@openzeppelin/contracts/token/ERC20/extensions/ERC4626.sol";

import {RealWiringFixture} from "./RealWiringFixture.sol";
import {CuratorAllocator} from "../contracts/CuratorAllocator.sol";
import {CuratorRegistry} from "../contracts/CuratorRegistry.sol";
import {CuratorVaultFactory} from "../contracts/CuratorVaultFactory.sol";
import {CuratorBondEscrow} from "../contracts/vaults/CuratorBondEscrow.sol";
import {CuratorVault} from "../contracts/vaults/CuratorVault.sol";
import {AllowAllDeploymentVaultProvenance, deployCuratorVaultFactory} from "./mocks/MockDeploymentVaultProvenance.sol";
import {MockVenue} from "./CuratorVault.t.sol";

/// @notice Characterizes E1's ordinary-exit gap after a real Cdp fresh-mint Carry draw.
contract CarryE1RealCdpExitGapTest is RealWiringFixture {
    address internal constant CURATOR = address(0xCA);
    uint256 internal constant BORROW = 100e18;
    uint256 internal constant SHARES_PER_BORROW = BORROW * 1e6;

    CuratorRegistry internal registry;
    CuratorAllocator internal allocator;
    CuratorVaultFactory internal factory;
    CuratorVault internal vault;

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
                        name: "E1 Real Carry Vault",
                        symbol: "e1rcv",
                        cdt: address(cdt),
                        registry: address(registry),
                        drawTracker: address(transmuter),
                        revenueDistributor: address(revdist),
                        timelock: 1 days,
                        bufferTargetWad: 0
                    }),
                    bytes32("e1-real-cdp-exit-gap")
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
        // Cover two cumulative Carry draws into this same vault.
        uint256 bond = escrow.requiredBondForAum(BORROW * 2);
        uint256 bridge = escrow.requiredBridgeForAum(BORROW * 2);
        vm.prank(OWNER);
        usdc.mint(CURATOR, bond + bridge);
        vm.startPrank(CURATOR);
        usdc.approve(address(escrow), bond + bridge);
        escrow.contribute(bond);
        escrow.contributeBridge(bridge);
        vm.stopPrank();

        // Senior paired deposits are the Transmuter's real draw inventory.
        _seedPairedInventory(BOB, WETH, BORROW * 2);
    }

    function test_OrdinaryExitDebitsRealCarryPrincipalButLeavesExposure() public {
        vm.prank(ALICE);
        uint256 pid = cdp.deposit(0, ALICE, _funds(WETH, 1000e18));
        uint256 pairedBefore = usdc.balanceOf(address(vault));

        vm.prank(ALICE);
        uint256 shares = cdp.increaseDebtAndCarry(pid, WETH, BORROW, address(vault));

        (, address positionOwner,,,,) = cdp.position(pid);
        assertEq(positionOwner, ALICE, "real position owner");
        assertEq(cdp.positionDebt(pid), BORROW, "real Debt organ booked borrow");
        assertEq(allocator.boundPositionOf(ALICE, address(vault)), pid, "position bound");
        assertEq(vault.balanceOf(ALICE), shares, "borrower owns fresh Carry shares");
        assertEq(allocator.principalOf(ALICE, address(vault)), BORROW, "fresh principal booked");
        assertEq(registry.trackedAum(address(vault)), BORROW, "fresh AUM booked");
        assertEq(usdc.balanceOf(address(vault)) - pairedBefore, BORROW, "paired draw delivered");
        assertEq(vault.idleLedger(), BORROW, "paired output recognized as idle");
        assertEq(transmuter.liveVaultExposure(address(vault)), BORROW, "draw exposure booked");

        uint256 exitShares = shares / 4;
        uint256 pairedBeforeExit = usdc.balanceOf(ALICE);
        vm.prank(ALICE);
        vault.redeem(exitShares, ALICE, ALICE);

        assertEq(usdc.balanceOf(ALICE) - pairedBeforeExit, BORROW / 4, "ordinary exit paid exact quarter");
        assertEq(vault.idleLedger(), BORROW * 3 / 4, "paired idle debited by exit");
        assertEq(vault.balanceOf(ALICE), shares - exitShares, "shares reduced");
        assertEq(allocator.shareOf(ALICE, address(vault)), shares - exitShares, "share book reduced");
        assertEq(allocator.principalOf(ALICE, address(vault)), BORROW * 3 / 4, "principal reduced");
        assertEq(registry.trackedAum(address(vault)), BORROW * 3 / 4, "AUM reduced");
        assertEq(cdp.positionDebt(pid), BORROW, "borrower debt remains live");
        assertEq(transmuter.drawnOf(address(vault)), BORROW, "original draw retained");
        assertEq(transmuter.retiredOf(address(vault)), 0, "ordinary exit did not retire draw");
        // E1 cutover target: ordinary borrower exits settle their associated
        // position-carry exposure. Today the draw remains exposed after exit.
        assertEq(transmuter.liveVaultExposure(address(vault)), BORROW, "known E1 exit gap");
        assertEq(registry.redemptionExposure(address(vault)), BORROW, "redemption weight remains live");
    }

    /// @notice Characterizes a full ordinary exit against a real fresh-mint
    ///         Carry debt. E1 cutover must retire the exited exposure; today's
    ///         vault-wide Transmuter ledger still carries the full draw.
    function test_FullOrdinaryExitClearsBorrowerCapitalButLeavesExposure() public {
        vm.prank(ALICE);
        uint256 pid = cdp.deposit(0, ALICE, _funds(WETH, 1000e18));
        vm.prank(ALICE);
        uint256 shares = cdp.increaseDebtAndCarry(pid, WETH, BORROW, address(vault));
        assertEq(shares, SHARES_PER_BORROW, "real Carry shares before full exit");
        assertEq(allocator.boundPositionOf(ALICE, address(vault)), pid, "real position bound");
        assertEq(cdp.positionDebt(pid), BORROW, "real debt before full exit");
        assertEq(vault.idleLedger(), BORROW, "paired inventory before full exit");

        uint256 pairedBefore = usdc.balanceOf(ALICE);
        vm.prank(ALICE);
        uint256 paid = vault.redeem(shares, ALICE, ALICE);

        assertEq(paid, BORROW, "exact full paired payout");
        assertEq(usdc.balanceOf(ALICE) - pairedBefore, BORROW, "borrower received full paired payout");
        assertEq(vault.balanceOf(ALICE), 0, "no borrower vault shares");
        assertEq(allocator.shareOf(ALICE, address(vault)), 0, "no borrower allocator shares");
        assertEq(allocator.principalOf(ALICE, address(vault)), 0, "no borrower allocator principal");
        assertEq(allocator.boundPositionOf(ALICE, address(vault)), 0, "allocator binding clears on full exit");
        assertEq(registry.trackedAum(address(vault)), 0, "no tracked vault AUM");
        assertEq(usdc.balanceOf(address(vault)), 0, "no vault paired balance");
        assertEq(vault.idleLedger(), 0, "no paired idle ledger");
        assertEq(cdp.positionDebt(pid), BORROW, "real CDP debt survives ordinary exit");
        assertEq(transmuter.drawnOf(address(vault)), BORROW, "original draw retained");
        assertEq(transmuter.retiredOf(address(vault)), 0, "full ordinary exit did not retire draw");
        assertEq(transmuter.liveVaultExposure(address(vault)), BORROW, "known E1 full-exit gap");
        assertEq(registry.redemptionExposure(address(vault)), BORROW, "registry still sees live draw exposure");
    }

    /// @notice A paused venue makes the actual queued paired assets unavailable.
    ///         Ordinary redemption rejects in preflight and preserves the
    ///         real Carry books before entering the burn path.
    function test_IlliquidVenueOrdinaryExitPreflightPreservesBooks() public {
        MockVenue venue = new MockVenue(IERC20(address(usdc)));
        vm.prank(CURATOR);
        vault.submitCap(address(venue), BORROW);
        vm.warp(block.timestamp + 1 days);
        vault.acceptCap(address(venue));
        address[] memory queue = new address[](1);
        queue[0] = address(venue);
        vm.prank(CURATOR);
        vault.setSupplyQueue(queue);

        vm.prank(ALICE);
        uint256 pid = cdp.deposit(0, ALICE, _funds(WETH, 1000e18));
        vm.prank(ALICE);
        uint256 shares = cdp.increaseDebtAndCarry(pid, WETH, BORROW, address(vault));
        assertEq(shares, SHARES_PER_BORROW, "real Carry shares deployed");
        assertEq(vault.idleLedger(), 0, "real queue deployed all paired idle");
        assertEq(usdc.balanceOf(address(venue)), BORROW, "paired backing held by venue");
        assertEq(venue.balanceOf(address(vault)), BORROW, "vault owns venue shares");
        assertEq(venue.totalAssets(), BORROW, "venue reports actual paired custody");
        assertEq(vault.totalAssets(), BORROW, "vault still values deployed paired backing");

        venue.setBricked(true);
        assertEq(vault.maxWithdraw(ALICE), 0, "paused venue gives no withdrawable paired assets");
        assertEq(vault.maxRedeem(ALICE), 0, "paused venue exposes no instant liquidity");
        uint256 pairedBefore = usdc.balanceOf(ALICE);
        vm.prank(ALICE);
        vm.expectRevert(abi.encodeWithSelector(ERC4626.ERC4626ExceededMaxRedeem.selector, ALICE, shares / 4, 0));
        vault.redeem(shares / 4, ALICE, ALICE);

        assertEq(usdc.balanceOf(ALICE), pairedBefore, "failed exit transferred no paired assets");
        assertEq(vault.balanceOf(ALICE), shares, "borrower shares rolled back");
        assertEq(allocator.shareOf(ALICE, address(vault)), shares, "allocator shares rolled back");
        assertEq(allocator.principalOf(ALICE, address(vault)), BORROW, "allocator principal rolled back");
        assertEq(registry.trackedAum(address(vault)), BORROW, "Registry AUM rolled back");
        assertEq(vault.idleLedger(), 0, "idle ledger remains deployed");
        assertEq(usdc.balanceOf(address(venue)), BORROW, "venue retains paired backing");
        assertEq(cdp.positionDebt(pid), BORROW, "real CDP debt unchanged");
        assertEq(transmuter.liveVaultExposure(address(vault)), BORROW, "draw exposure unchanged");
        assertEq(registry.redemptionExposure(address(vault)), BORROW, "registry exposure unchanged");
    }

    /// @notice Characterizes service after an external venue resumes. This is
    ///         an ordinary exit after restored liquidity, not an E1 delayed
    ///         recovery or a settlement of the live Carry draw exposure.
    function test_DelayedVenueServicePermitsLaterPartialOrdinaryExit() public {
        MockVenue venue = new MockVenue(IERC20(address(usdc)));
        vm.prank(CURATOR);
        vault.submitCap(address(venue), BORROW);
        vm.warp(block.timestamp + 1 days);
        vault.acceptCap(address(venue));
        address[] memory queue = new address[](1);
        queue[0] = address(venue);
        vm.prank(CURATOR);
        vault.setSupplyQueue(queue);

        vm.prank(ALICE);
        uint256 pid = cdp.deposit(0, ALICE, _funds(WETH, 1000e18));
        vm.prank(ALICE);
        uint256 shares = cdp.increaseDebtAndCarry(pid, WETH, BORROW, address(vault));
        assertEq(shares, SHARES_PER_BORROW, "fresh Carry shares");
        assertEq(vault.idleLedger(), 0, "real supply queue deployed paired assets");
        assertEq(usdc.balanceOf(address(venue)), BORROW, "venue holds exact paired backing");
        assertEq(vault.totalAssets(), BORROW, "deployed backing stays valued");

        venue.setBricked(true);
        assertEq(vault.maxRedeem(ALICE), 0, "no instant service while venue is bricked");
        uint256 pairedBefore = usdc.balanceOf(ALICE);
        vm.prank(ALICE);
        vm.expectRevert(abi.encodeWithSelector(ERC4626.ERC4626ExceededMaxRedeem.selector, ALICE, shares / 4, 0));
        vault.redeem(shares / 4, ALICE, ALICE);
        assertEq(vault.balanceOf(ALICE), shares, "failed service burns no shares");
        assertEq(allocator.principalOf(ALICE, address(vault)), BORROW, "failed service debits no principal");
        assertEq(registry.trackedAum(address(vault)), BORROW, "failed service debits no AUM");
        assertEq(usdc.balanceOf(ALICE), pairedBefore, "failed service pays nothing");

        venue.setBricked(false);
        assertEq(vault.maxWithdraw(ALICE), BORROW, "venue makes paired assets withdrawable again");
        vm.prank(ALICE);
        uint256 paid = vault.redeem(shares / 4, ALICE, ALICE);

        assertEq(paid, BORROW / 4, "later ordinary exit exact payout");
        assertEq(usdc.balanceOf(ALICE) - pairedBefore, BORROW / 4, "later paired receipt");
        assertEq(vault.balanceOf(ALICE), shares * 3 / 4, "later borrower shares");
        assertEq(allocator.shareOf(ALICE, address(vault)), shares * 3 / 4, "later allocator shares");
        assertEq(allocator.principalOf(ALICE, address(vault)), BORROW * 3 / 4, "later principal");
        assertEq(allocator.boundPositionOf(ALICE, address(vault)), pid, "partial exit keeps real binding");
        assertEq(registry.trackedAum(address(vault)), BORROW * 3 / 4, "later AUM");
        assertEq(vault.idleLedger(), 0, "withdrawn paired assets immediately paid out");
        assertEq(usdc.balanceOf(address(vault)), 0, "no idle paired custody remains");
        assertEq(usdc.balanceOf(address(venue)), BORROW * 3 / 4, "venue retains exact paired remainder");
        assertEq(venue.balanceOf(address(vault)), BORROW * 3 / 4, "vault retains exact venue shares");
        assertEq(cdp.positionDebt(pid), BORROW, "real CDP debt remains live");
        assertEq(transmuter.liveVaultExposure(address(vault)), BORROW, "known E1 exit exposure remains");
        assertEq(registry.redemptionExposure(address(vault)), BORROW, "registry exposure remains live");
    }

    /// @notice Repeated ordinary exits burn a quarter, another quarter, then
    ///         the final half. All amounts divide evenly in this baseline.
    ///         The E1 cutover must change the currently persistent exposure.
    function test_RepeatedQuarterOrdinaryExitsClearFinalSharesButLeaveExposure() public {
        vm.prank(ALICE);
        uint256 pid = cdp.deposit(0, ALICE, _funds(WETH, 1000e18));
        vm.prank(ALICE);
        uint256 shares = cdp.increaseDebtAndCarry(pid, WETH, BORROW, address(vault));
        assertEq(shares, SHARES_PER_BORROW, "fresh Carry shares");

        uint256[3] memory burnedShares;
        burnedShares[0] = shares / 4;
        burnedShares[1] = shares / 4;
        burnedShares[2] = shares / 2;
        uint256[3] memory paidAssets;
        paidAssets[0] = BORROW / 4;
        paidAssets[1] = BORROW / 4;
        paidAssets[2] = BORROW / 2;

        uint256 remainingShares = shares;
        uint256 remainingPrincipal = BORROW;
        for (uint256 i; i < 3; ++i) {
            uint256 pairedBefore = usdc.balanceOf(ALICE);
            vm.prank(ALICE);
            uint256 paid = vault.redeem(burnedShares[i], ALICE, ALICE);
            remainingShares -= burnedShares[i];
            remainingPrincipal -= paidAssets[i];

            assertEq(paid, paidAssets[i], "exact per-step paired payout");
            assertEq(usdc.balanceOf(ALICE) - pairedBefore, paidAssets[i], "exact per-step paired receipt");
            assertEq(vault.balanceOf(ALICE), remainingShares, "exact per-step vault shares");
            assertEq(allocator.shareOf(ALICE, address(vault)), remainingShares, "exact per-step allocator shares");
            assertEq(allocator.principalOf(ALICE, address(vault)), remainingPrincipal, "exact per-step principal");
            assertEq(registry.trackedAum(address(vault)), remainingPrincipal, "exact per-step AUM");
            assertEq(vault.idleLedger(), remainingPrincipal, "exact per-step paired idle");
            assertEq(usdc.balanceOf(address(vault)), remainingPrincipal, "exact per-step paired custody");
            assertEq(
                allocator.boundPositionOf(ALICE, address(vault)), i == 2 ? 0 : pid, "binding clears only at final exit"
            );
            assertEq(cdp.positionDebt(pid), BORROW, "ordinary exit leaves CDP debt live");
            assertEq(transmuter.liveVaultExposure(address(vault)), BORROW, "known E1 exposure persists");
        }
        assertEq(usdc.balanceOf(ALICE), BORROW, "all paired assets eventually paid");
        assertEq(transmuter.retiredOf(address(vault)), 0, "ordinary exits retire no draw");
        assertEq(registry.redemptionExposure(address(vault)), BORROW, "registry still sees live exposure");
    }

    /// @notice Characterizes one stranded paired wei from ERC-4626 virtual
    ///         offset rounding after an awkward real draw and sub-native share
    ///         burns. No borrower shares/principal/AUM remain, yet the vault
    ///         holds the wei and current E1 leaves the full draw exposed.
    function test_AwkwardRealDrawUnevenExitsStrandOnePairedWei() public {
        uint256 draw = BORROW + 17;
        vm.prank(ALICE);
        uint256 pid = cdp.deposit(0, ALICE, _funds(WETH, 1000e18));
        vm.prank(ALICE);
        uint256 shares = cdp.increaseDebtAndCarry(pid, WETH, draw, address(vault));
        assertGt(shares, 0, "real Carry minted shares");
        assertEq(cdp.positionDebt(pid), draw, "real Cdp booked awkward debt");
        assertEq(vault.idleLedger(), draw, "real draw delivered awkward paired amount");
        assertEq(allocator.principalOf(ALICE, address(vault)), draw, "awkward principal booked");
        assertEq(registry.trackedAum(address(vault)), draw, "awkward AUM booked");

        uint256[3] memory burns;
        burns[0] = shares / 3 + 1;
        burns[1] = shares / 7 + 3;
        burns[2] = shares - burns[0] - burns[1];
        uint256 expectedShares = shares;
        uint256 expectedPrincipal = draw;
        uint256 cumulativePaid;
        uint256 aliceBefore = usdc.balanceOf(ALICE);

        for (uint256 i; i < burns.length; ++i) {
            uint256 burn = burns[i];
            uint256 principalDebit = burn == expectedShares
                ? expectedPrincipal
                : (expectedPrincipal * burn + expectedShares - 1) / expectedShares;
            uint256 beforePaid = usdc.balanceOf(ALICE);
            vm.prank(ALICE);
            uint256 paid = vault.redeem(burn, ALICE, ALICE);
            assertGt(paid, 0, "each uneven burn receives paired assets");
            assertEq(usdc.balanceOf(ALICE) - beforePaid, paid, "measured per-step paired payout");

            expectedShares -= burn;
            expectedPrincipal -= principalDebit;
            cumulativePaid += paid;
            assertEq(vault.balanceOf(ALICE), expectedShares, "uneven per-step vault shares");
            assertEq(allocator.shareOf(ALICE, address(vault)), expectedShares, "uneven per-step allocator shares");
            assertEq(allocator.principalOf(ALICE, address(vault)), expectedPrincipal, "ceil-rounded principal debit");
            assertEq(registry.trackedAum(address(vault)), expectedPrincipal, "rounded per-step AUM");
            assertEq(vault.idleLedger() + cumulativePaid, draw, "paired idle plus payouts conserves draw");
            assertEq(
                usdc.balanceOf(address(vault)) + cumulativePaid, draw, "paired custody plus payouts conserves draw"
            );
            assertEq(allocator.boundPositionOf(ALICE, address(vault)), i == 2 ? 0 : pid, "binding clears on last burn");
            assertEq(cdp.positionDebt(pid), draw, "ordinary exits leave awkward Cdp debt live");
            assertEq(transmuter.liveVaultExposure(address(vault)), draw, "known E1 exposure persists");
        }

        assertEq(cumulativePaid, draw - 1, "rounding leaves one paired wei after all shares burn");
        assertEq(usdc.balanceOf(ALICE) - aliceBefore, draw - 1, "borrower receives draw less one wei");
        assertEq(vault.balanceOf(ALICE), 0, "no borrower share dust");
        assertEq(allocator.shareOf(ALICE, address(vault)), 0, "no allocator share dust");
        assertEq(allocator.principalOf(ALICE, address(vault)), 0, "no principal dust");
        assertEq(registry.trackedAum(address(vault)), 0, "no Registry AUM dust");
        assertEq(vault.idleLedger(), 1, "one paired wei remains idle");
        assertEq(usdc.balanceOf(address(vault)), 1, "one real paired wei remains in vault custody");
        assertEq(allocator.boundPositionOf(ALICE, address(vault)), 0, "final binding cleared");
        assertEq(transmuter.drawnOf(address(vault)), draw, "original awkward draw retained");
        assertEq(transmuter.retiredOf(address(vault)), 0, "ordinary exits retire no draw");
        assertEq(registry.redemptionExposure(address(vault)), draw, "registry still sees original exposure");

        // Use the remaining real paired tranche inventory for a second real
        // borrower. This checks whether a later fresh draw consumes the wei
        // without inventing a donation or altering the vault's accounting.
        uint256 bobDraw = BORROW - 17;
        vm.prank(BOB);
        uint256 bobPid = cdp.deposit(0, BOB, _funds(WETH, 1000e18));
        vm.prank(BOB);
        uint256 bobShares = cdp.increaseDebtAndCarry(bobPid, WETH, bobDraw, address(vault));
        assertGt(bobShares, 0, "later real Carry mints shares");
        assertEq(vault.idleLedger(), bobDraw + 1, "later draw joins the stranded wei");
        assertEq(usdc.balanceOf(address(vault)), bobDraw + 1, "later paired custody includes stranded wei");
        assertEq(registry.trackedAum(address(vault)), bobDraw, "later AUM excludes earlier dust");

        uint256 bobBefore = usdc.balanceOf(BOB);
        vm.prank(BOB);
        uint256 bobPaid = vault.redeem(bobShares, BOB, BOB);
        assertEq(bobPaid, bobDraw, "later borrower receives only their real draw");
        assertEq(usdc.balanceOf(BOB) - bobBefore, bobDraw, "later paired payout measured");
        assertEq(vault.idleLedger(), 1, "later full exit does not absorb earlier wei");
        assertEq(usdc.balanceOf(address(vault)), 1, "earlier wei remains in real custody");
        assertEq(vault.balanceOf(BOB), 0, "later borrower shares clear");
        assertEq(allocator.shareOf(BOB, address(vault)), 0, "later allocator shares clear");
        assertEq(allocator.principalOf(BOB, address(vault)), 0, "later principal clears");
        assertEq(allocator.boundPositionOf(BOB, address(vault)), 0, "later binding clears");
        assertEq(registry.trackedAum(address(vault)), 0, "later AUM clears independently");
        assertEq(transmuter.liveVaultExposure(address(vault)), BORROW * 2, "both real draws stay exposed");
    }

    /// @notice Characterizes the current E1 gap with two real, distinct CDP
    ///         borrowers sharing one vault. The E1 cutover must change the
    ///         expected exit exposure; this test does not claim position-level
    ///         isolation of the Transmuter's vault-wide draw ledger.
    function test_TwoRealBorrowersOneOrdinaryExitLeavesAggregateExposure() public {
        vm.prank(ALICE);
        uint256 alicePid = cdp.deposit(0, ALICE, _funds(WETH, 1000e18));
        vm.prank(BOB);
        uint256 bobPid = cdp.deposit(0, BOB, _funds(WETH, 1000e18));
        assertTrue(alicePid != bobPid, "distinct real CDP positions");

        uint256 vaultPairedBefore = usdc.balanceOf(address(vault));
        vm.prank(ALICE);
        uint256 aliceShares = cdp.increaseDebtAndCarry(alicePid, WETH, BORROW, address(vault));
        vm.prank(BOB);
        uint256 bobShares = cdp.increaseDebtAndCarry(bobPid, WETH, BORROW, address(vault));

        (, address aliceOwner,,,,) = cdp.position(alicePid);
        (, address bobOwner,,,,) = cdp.position(bobPid);
        assertEq(aliceOwner, ALICE, "Alice owns her real position");
        assertEq(bobOwner, BOB, "Bob owns his real position");
        assertEq(cdp.positionDebt(alicePid), BORROW, "Alice real debt");
        assertEq(cdp.positionDebt(bobPid), BORROW, "Bob real debt");
        assertEq(allocator.boundPositionOf(ALICE, address(vault)), alicePid, "Alice binding");
        assertEq(allocator.boundPositionOf(BOB, address(vault)), bobPid, "Bob binding");
        assertEq(aliceShares, SHARES_PER_BORROW, "Alice exact initial shares");
        assertEq(bobShares, SHARES_PER_BORROW, "Bob exact initial shares");
        assertEq(vault.balanceOf(ALICE), SHARES_PER_BORROW, "Alice vault shares before exit");
        assertEq(vault.balanceOf(BOB), SHARES_PER_BORROW, "Bob vault shares before exit");
        assertEq(allocator.shareOf(ALICE, address(vault)), SHARES_PER_BORROW, "Alice allocator shares before exit");
        assertEq(allocator.shareOf(BOB, address(vault)), SHARES_PER_BORROW, "Bob allocator shares before exit");
        assertEq(allocator.principalOf(ALICE, address(vault)), BORROW, "Alice principal before exit");
        assertEq(allocator.principalOf(BOB, address(vault)), BORROW, "Bob principal before exit");
        assertEq(registry.trackedAum(address(vault)), BORROW * 2, "aggregate AUM before exit");
        assertEq(usdc.balanceOf(address(vault)) - vaultPairedBefore, BORROW * 2, "both paired draws delivered");
        assertEq(vault.idleLedger(), BORROW * 2, "both paired draws idle");
        assertEq(transmuter.liveVaultExposure(address(vault)), BORROW * 2, "aggregate live exposure before exit");

        uint256 alicePairedBefore = usdc.balanceOf(ALICE);
        vm.prank(ALICE);
        uint256 exitAssets = vault.redeem(aliceShares / 4, ALICE, ALICE);

        assertEq(exitAssets, BORROW / 4, "Alice exact paired exit");
        assertEq(usdc.balanceOf(ALICE) - alicePairedBefore, BORROW / 4, "Alice received paired assets");
        assertEq(usdc.balanceOf(address(vault)) - vaultPairedBefore, BORROW * 7 / 4, "vault paired balance after exit");
        assertEq(vault.idleLedger(), BORROW * 7 / 4, "vault idle after exit");
        assertEq(vault.balanceOf(ALICE), SHARES_PER_BORROW * 3 / 4, "Alice vault shares after exit");
        assertEq(vault.balanceOf(BOB), SHARES_PER_BORROW, "Bob vault shares unchanged");
        assertEq(
            allocator.shareOf(ALICE, address(vault)), SHARES_PER_BORROW * 3 / 4, "Alice allocator shares after exit"
        );
        assertEq(allocator.shareOf(BOB, address(vault)), SHARES_PER_BORROW, "Bob allocator shares unchanged");
        assertEq(allocator.principalOf(ALICE, address(vault)), BORROW * 3 / 4, "Alice principal after exit");
        assertEq(allocator.principalOf(BOB, address(vault)), BORROW, "Bob principal unchanged");
        assertEq(registry.trackedAum(address(vault)), BORROW * 7 / 4, "aggregate AUM after exit");
        assertEq(cdp.positionDebt(alicePid), BORROW, "Alice CDP debt remains live");
        assertEq(cdp.positionDebt(bobPid), BORROW, "Bob CDP debt remains live");
        assertEq(allocator.boundPositionOf(ALICE, address(vault)), alicePid, "Alice binding remains");
        assertEq(allocator.boundPositionOf(BOB, address(vault)), bobPid, "Bob binding remains");
        assertEq(transmuter.drawnOf(address(vault)), BORROW * 2, "both draws retained");
        assertEq(transmuter.retiredOf(address(vault)), 0, "ordinary exit retires neither draw");
        // Characterization of the production gap, not the E1 target: the
        // vault-wide exposure still includes Alice's exited quarter.
        assertEq(transmuter.liveVaultExposure(address(vault)), BORROW * 2, "known E1 aggregate exit gap");
        assertEq(registry.redemptionExposure(address(vault)), BORROW * 2, "redemption exposure remains live");
    }
}
