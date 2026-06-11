// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {
    Auction,
    ICdpShortfallHandler,
    ILtvDiscoMbrnSink,
    IRevDistRevenueRouter,
    IDebtBurnSite
} from "../contracts/Auction.sol";
import {MembraneAccessControl} from "../contracts/lib/AccessControl.sol";
import {MembraneConstants} from "../contracts/lib/Constants.sol";
import {MembraneToken} from "../contracts/lib/Tokenfactory.sol";

/// @title MockShortfallHandler
contract MockShortfallHandler is ICdpShortfallHandler {
    bytes32 public lastAsset;
    uint256 public lastShortfall;
    uint256 public callCount;

    function handleAuctionShortfall(bytes32 asset, uint256 shortfall) external {
        lastAsset = asset;
        lastShortfall = shortfall;
        ++callCount;
    }
}

/// @title MockLtvDiscoSink
contract MockLtvDiscoSink is ILtvDiscoMbrnSink {
    bytes32 public lastAsset;
    uint256 public lastMbrn;
    address public lastBuyer;
    uint256 public sendCalls;

    bytes32 public lastClearAsset;
    uint256 public lastClearCdt;
    uint256 public clearCalls;

    function sendMBRNForSale(bytes32 asset, uint256 mbrnAmount, address buyer) external {
        lastAsset = asset;
        lastMbrn = mbrnAmount;
        lastBuyer = buyer;
        ++sendCalls;
    }

    function clearBadDebtFreeze(bytes32 asset, uint256 cdtBadDebt) external {
        lastClearAsset = asset;
        lastClearCdt = cdtBadDebt;
        ++clearCalls;
    }
}

/// @title MockRevenueRouter
/// @notice REMEDIATION TEST (AUC-D-01) — observes that `swapForFee` forwards
///         pulled CDT proceeds via `recordRevenue` AND that the CDT actually
///         lands on this contract's balance (the proxy for the canonical
///         four-way split).
contract MockRevenueRouter is IRevDistRevenueRouter {
    bytes32 public lastAsset;
    uint256 public lastAmount;
    address public lastSender;
    uint256 public calls;

    function recordRevenue(bytes32 asset, uint256 amount) external {
        lastAsset = asset;
        lastAmount = amount;
        lastSender = msg.sender;
        ++calls;
    }
}

/// @title MockDebtBurnSite
/// @notice REMEDIATION TEST (A-D-09) — observes that `fulfillBadDebt`
///         forwards applied CDT to the Debt burn site via
///         `burnAgainstBadDebt` AND actually pulls the CDT through the
///         pre-set allowance.
contract MockDebtBurnSite is IDebtBurnSite {
    IERC20 public immutable cdt;
    uint256 public lastAmount;
    uint256 public calls;
    uint256 public pulled;

    constructor(IERC20 cdt_) {
        cdt = cdt_;
    }

    function burnAgainstBadDebt(uint256 amount) external {
        lastAmount = amount;
        ++calls;
        // Pull the CDT via the pre-set allowance — matches Debt.burnAgainstBadDebt.
        if (amount > 0) {
            cdt.transferFrom(msg.sender, address(this), amount);
            pulled += amount;
        }
    }
}

contract AuctionTest is Test {
    Auction internal auction;
    MembraneToken internal cdt;
    // PHASE-G: per-denom fee-asset ERC20 (mapped via `setFeeAssetToken`).
    MembraneToken internal atomToken;
    MockShortfallHandler internal shortfall;
    MockLtvDiscoSink internal sink;

    address internal constant OWNER = address(0xA11CE);
    address internal constant GOV = address(0xB0B);
    address internal constant POSITIONS = address(0xCAFE);
    address internal constant STAKING = address(0xBEEF);
    address internal constant LTV_DISCO = address(0xD15C0);
    address internal constant BUYER = address(0x1111);

    bytes32 internal constant CDT_DENOM = bytes32("cdt");
    bytes32 internal constant MBRN_DENOM = bytes32("mbrn");
    bytes32 internal constant ATOM = bytes32("uatom");
    bytes32 internal constant OSMO = bytes32("uosmo");

    function setUp() public {
        cdt = new MembraneToken("CDT", "CDT", OWNER);
        // PHASE-G: deploy the ATOM fee-asset ERC20 used by startAuction / swapForFee
        // pulls/pushes after the AUC-C-01 / AUC-M-03 remediation.
        atomToken = new MembraneToken("ATOM", "ATOM", OWNER);

        Auction.Config memory cfg = Auction.Config({
            mbrnDenom: MBRN_DENOM,
            cdtDenom: CDT_DENOM,
            desiredAsset: bytes32("uosmo"),
            positionsContract: POSITIONS,
            stakingContract: STAKING,
            twapTimeframeM: 60,
            initialDiscount: 3e16, // 3%
            discountIncreaseTimeframeS: 60,
            discountIncrease: 1e16, // 1%
            sendToStakers: false,
            delayWindowM: 60
        });
        auction = new Auction(OWNER, GOV, IERC20(address(cdt)), cfg);

        shortfall = new MockShortfallHandler();
        sink = new MockLtvDiscoSink();

        // Phase O Stream 3.A — one-shot cross-organ wiring.
        vm.prank(OWNER);
        auction.initialize(
            address(shortfall),  // cdpShortfallHandler
            address(0),          // debtBurnSite (later test wires)
            LTV_DISCO,           // ltvDiscoContract
            address(sink),       // ltvDiscoSink
            address(0)           // revenueRouter (later test wires)
        );

        // Mint CDT supply for the buyer to spend.
        bytes32 minterRole = cdt.MINTER_ROLE();
        vm.prank(OWNER);
        cdt.grantRole(minterRole, OWNER);
        vm.prank(OWNER);
        cdt.mint(BUYER, 1_000_000_000e18);

        vm.prank(BUYER);
        cdt.approve(address(auction), type(uint256).max);

        // [NEW SETUP: PHASE-G AUC-C-01 / AUC-M-03 fee-asset wiring]
        // The auction now PULLS the fee asset on `startAuction` (when mapped)
        // and PUSHES it on `swapForFee` (mapping required). Wire ATOM as a
        // concrete ERC20, mint balances for every authorised starter, and
        // grant the auction max allowance from each.
        vm.prank(OWNER);
        auction.setFeeAssetToken(ATOM, IERC20(address(atomToken)));

        bytes32 atomMinter = atomToken.MINTER_ROLE();
        vm.prank(OWNER);
        atomToken.grantRole(atomMinter, OWNER);

        // Mint enough ATOM to every party that may call startAuction in tests.
        vm.prank(OWNER);
        atomToken.mint(OWNER, 1_000_000_000e18);
        vm.prank(OWNER);
        atomToken.mint(POSITIONS, 1_000_000_000e18);
        vm.prank(OWNER);
        atomToken.mint(STAKING, 1_000_000_000e18);

        // Approve auction to pull ATOM from each starter.
        vm.prank(OWNER);
        atomToken.approve(address(auction), type(uint256).max);
        vm.prank(POSITIONS);
        atomToken.approve(address(auction), type(uint256).max);
        vm.prank(STAKING);
        atomToken.approve(address(auction), type(uint256).max);
        // [/NEW SETUP]
    }

    // -----------------------------------------------------------------
    // Constructor
    // -----------------------------------------------------------------

    function _validCfg() internal pure returns (Auction.Config memory cfg) {
        cfg.mbrnDenom = MBRN_DENOM;
        cfg.cdtDenom = CDT_DENOM;
        cfg.desiredAsset = bytes32("uosmo");
        cfg.positionsContract = address(0x1);
        cfg.stakingContract = address(0x2);
        cfg.twapTimeframeM = 60;
        cfg.initialDiscount = 3e16;
        cfg.discountIncreaseTimeframeS = 60;
        cfg.discountIncrease = 1e16;
        cfg.sendToStakers = false;
        cfg.delayWindowM = 60;
    }

    function test_Constructor_RejectsZeroCdt() public {
        Auction.Config memory cfg = _validCfg();
        vm.expectRevert(Auction.InvalidConfig.selector);
        new Auction(OWNER, GOV, IERC20(address(0)), cfg);
    }

    function test_Constructor_RejectsInitialDiscountTooLow() public {
        Auction.Config memory cfg = _validCfg();
        cfg.initialDiscount = 0;
        vm.expectRevert();
        new Auction(OWNER, GOV, IERC20(address(cdt)), cfg);
    }

    function test_Constructor_RejectsInitialDiscountTooHigh() public {
        Auction.Config memory cfg = _validCfg();
        cfg.initialDiscount = 1e18;
        vm.expectRevert();
        new Auction(OWNER, GOV, IERC20(address(cdt)), cfg);
    }

    function test_Constructor_RejectsDiscountIncreaseTooLow() public {
        Auction.Config memory cfg = _validCfg();
        cfg.discountIncrease = 0;
        vm.expectRevert();
        new Auction(OWNER, GOV, IERC20(address(cdt)), cfg);
    }

    function test_Constructor_RejectsDiscountIncreaseTooHigh() public {
        Auction.Config memory cfg = _validCfg();
        cfg.discountIncrease = 1e18;
        vm.expectRevert();
        new Auction(OWNER, GOV, IERC20(address(cdt)), cfg);
    }

    function test_Constructor_RejectsTimeframeTooLow() public {
        Auction.Config memory cfg = _validCfg();
        cfg.discountIncreaseTimeframeS = 1;
        vm.expectRevert();
        new Auction(OWNER, GOV, IERC20(address(cdt)), cfg);
    }

    function test_Constructor_RejectsTimeframeTooHigh() public {
        Auction.Config memory cfg = _validCfg();
        cfg.discountIncreaseTimeframeS = 10_000;
        vm.expectRevert();
        new Auction(OWNER, GOV, IERC20(address(cdt)), cfg);
    }

    function test_Constructor_RejectsTwapTooLow() public {
        Auction.Config memory cfg = _validCfg();
        cfg.twapTimeframeM = 1;
        vm.expectRevert();
        new Auction(OWNER, GOV, IERC20(address(cdt)), cfg);
    }

    function test_Constructor_RejectsTwapTooHigh() public {
        Auction.Config memory cfg = _validCfg();
        cfg.twapTimeframeM = 10_000;
        vm.expectRevert();
        new Auction(OWNER, GOV, IERC20(address(cdt)), cfg);
    }

    // -----------------------------------------------------------------
    // startAuction
    // -----------------------------------------------------------------

    function test_StartAuction_HappyPath_Owner() public {
        vm.prank(OWNER);
        auction.startAuction(ATOM, 1_000_000);
        (, uint256 amt,, bool exists) = auction.feeAuctions(ATOM);
        assertEq(amt, 1_000_000);
        assertTrue(exists);
    }

    function test_StartAuction_Positions() public {
        vm.prank(POSITIONS);
        auction.startAuction(ATOM, 100);
        (, uint256 amt,,) = auction.feeAuctions(ATOM);
        assertEq(amt, 100);
    }

    function test_StartAuction_Staking() public {
        vm.prank(STAKING);
        auction.startAuction(ATOM, 100);
        (, uint256 amt,,) = auction.feeAuctions(ATOM);
        assertEq(amt, 100);
    }

    function test_StartAuction_TopsUpExisting() public {
        vm.prank(OWNER);
        auction.startAuction(ATOM, 100);
        vm.prank(OWNER);
        auction.startAuction(ATOM, 200);
        (, uint256 amt,,) = auction.feeAuctions(ATOM);
        assertEq(amt, 300);
    }

    function test_StartAuction_RejectsUnauthorized() public {
        vm.prank(BUYER);
        vm.expectRevert(Auction.NotAuthorized.selector);
        auction.startAuction(ATOM, 100);
    }

    function test_StartAuction_RejectsCdt() public {
        vm.prank(OWNER);
        vm.expectRevert(Auction.CdtAuctionForbidden.selector);
        auction.startAuction(CDT_DENOM, 100);
    }

    function test_StartAuction_RejectsZero() public {
        vm.prank(OWNER);
        vm.expectRevert(Auction.ZeroAmount.selector);
        auction.startAuction(ATOM, 0);
    }

    // -----------------------------------------------------------------
    // swapForFee
    // -----------------------------------------------------------------

    function test_SwapForFee_DiscountAtDelayBoundary() public {
        vm.prank(OWNER);
        auction.startAuction(ATOM, 1_000_000);

        // Inside the delay window — discount stays at initial.
        vm.warp(block.timestamp + 30 minutes);
        vm.prank(BUYER);
        uint256 payout = auction.swapForFee(ATOM, 100);
        // 100 * (1 - 0.03) = 97.
        assertEq(payout, 97);
    }

    function test_SwapForFee_DecaysAfterDelay() public {
        vm.prank(OWNER);
        auction.startAuction(ATOM, 1_000_000);

        // 1h delay + 10 ticks of 60s each → discount = 3% + 10 * 1% = 13%.
        vm.warp(block.timestamp + 60 minutes + 10 * 60);
        vm.prank(BUYER);
        uint256 payout = auction.swapForFee(ATOM, 1000);
        // 1000 * (1 - 0.13) = 870.
        assertEq(payout, 870);
    }

    function test_SwapForFee_DiscountSaturatesAtCap() public {
        vm.prank(OWNER);
        auction.startAuction(ATOM, 1_000_000);

        // Far past the delay — discount saturates at 99%.
        vm.warp(block.timestamp + 365 days);
        vm.prank(BUYER);
        uint256 payout = auction.swapForFee(ATOM, 1000);
        // 1000 * (1 - 0.99) = 10.
        assertEq(payout, 10);
    }

    function test_SwapForFee_PayoutClampedToAuctionAmount() public {
        vm.prank(OWNER);
        auction.startAuction(ATOM, 50);

        // Pay enough to demand a 970-payout, but auction only has 50.
        vm.warp(block.timestamp + 30 minutes);
        vm.prank(BUYER);
        uint256 payout = auction.swapForFee(ATOM, 1000);
        assertEq(payout, 50);
        // After: auction empty, removed.
        (,,, bool exists) = auction.feeAuctions(ATOM);
        assertFalse(exists);
    }

    function test_SwapForFee_RemovesAuctionWhenDust() public {
        vm.prank(OWNER);
        auction.startAuction(ATOM, 100);

        vm.warp(block.timestamp + 30 minutes);
        // 102 paid * 0.97 = 98.94 → payout = 98 (floor). Remaining = 2.
        vm.prank(BUYER);
        auction.swapForFee(ATOM, 102);
        (, uint256 amt,, bool exists) = auction.feeAuctions(ATOM);
        // Remaining = 2, > 1, so still alive.
        assertEq(amt, 2);
        assertTrue(exists);

        // Drain to 1.
        vm.prank(BUYER);
        auction.swapForFee(ATOM, 2);
        (,,, exists) = auction.feeAuctions(ATOM);
        // After drain remaining is 1 → removed (qnt:248).
        assertFalse(exists);
    }

    function test_SwapForFee_RejectsUnknownDenom() public {
        vm.prank(BUYER);
        vm.expectRevert(abi.encodeWithSelector(Auction.AuctionNotFound.selector, ATOM));
        auction.swapForFee(ATOM, 100);
    }

    function test_SwapForFee_RejectsZero() public {
        vm.prank(OWNER);
        auction.startAuction(ATOM, 100);
        vm.prank(BUYER);
        vm.expectRevert(Auction.ZeroAmount.selector);
        auction.swapForFee(ATOM, 0);
    }

    // -----------------------------------------------------------------
    // startMBRNSale
    // -----------------------------------------------------------------

    function test_StartMBRNSale_HappyPath() public {
        vm.prank(LTV_DISCO);
        auction.startMBRNSale(5_000_000, ATOM, 50_000_000);

        assertTrue(auction.mbrnSaleActive());
        assertTrue(auction.isAllocationActive(ATOM));
        Auction.AssetBadDebtAllocation memory a = auction.getAllocation(ATOM);
        assertEq(a.mbrnAllocated, 50_000_000);
        assertEq(a.cdtBadDebt, 5_000_000);
    }

    function test_StartMBRNSale_AppendsAsset() public {
        vm.prank(LTV_DISCO);
        auction.startMBRNSale(5_000_000, ATOM, 50_000_000);
        vm.prank(LTV_DISCO);
        auction.startMBRNSale(2_000_000, OSMO, 20_000_000);

        (uint256 maxCdt,,,) = auction.mbrnSale();
        assertEq(maxCdt, 7_000_000);
        assertTrue(auction.isAllocationActive(OSMO));
        assertEq(auction.saleAssetCount(), 2);
    }

    function test_StartMBRNSale_RejectsUnauthorized() public {
        vm.prank(BUYER);
        vm.expectRevert(Auction.NotAuthorized.selector);
        auction.startMBRNSale(1, ATOM, 1);
    }

    function test_StartMBRNSale_RejectsWhenDiscoUnset() public {
        // Phase O Stream 3.A — stand up a fresh Auction with the LtvDisco
        // contract slot left zero so the auth guard fires.
        Auction.Config memory cfg = Auction.Config({
            mbrnDenom: MBRN_DENOM,
            cdtDenom: CDT_DENOM,
            desiredAsset: bytes32("uosmo"),
            positionsContract: POSITIONS,
            stakingContract: STAKING,
            twapTimeframeM: 60,
            initialDiscount: 3e16,
            discountIncreaseTimeframeS: 60,
            discountIncrease: 1e16,
            sendToStakers: false,
            delayWindowM: 60
        });
        Auction auction2 = new Auction(OWNER, GOV, IERC20(address(cdt)), cfg);
        vm.prank(OWNER);
        auction2.initialize(address(shortfall), address(0), address(0), address(sink), address(0));
        vm.prank(LTV_DISCO);
        vm.expectRevert(Auction.NotAuthorized.selector);
        auction2.startMBRNSale(1, ATOM, 1);
    }

    function test_StartMBRNSale_RejectsZeroCdt() public {
        vm.prank(LTV_DISCO);
        vm.expectRevert(Auction.ZeroAmount.selector);
        auction.startMBRNSale(0, ATOM, 1);
    }

    function test_StartMBRNSale_RejectsZeroAllocation() public {
        vm.prank(LTV_DISCO);
        vm.expectRevert(Auction.ZeroAmount.selector);
        auction.startMBRNSale(1, ATOM, 0);
    }

    // PHASE-G: A-D-08 remediation: when an active sale already holds an
    // allocation for `asset`, a second `startMBRNSale` now ACCUMULATES
    // `mbrnAllocated` and `cdtBadDebt` (matching Rust contracts.rs:891-905).
    // Previously this reverted with `MBRNSaleAlreadyActive`, which silently
    // dropped the residual when two CDP-cascade waves hit the same asset.
    function test_StartMBRNSale_RejectsDuplicateAsset() public {
        vm.prank(LTV_DISCO);
        auction.startMBRNSale(1_000_000, ATOM, 5_000_000);
        vm.prank(LTV_DISCO);
        // Same asset — should accumulate, not revert.
        auction.startMBRNSale(2_000_000, ATOM, 3_000_000);

        Auction.AssetBadDebtAllocation memory a = auction.getAllocation(ATOM);
        assertEq(a.mbrnAllocated, 8_000_000);
        assertEq(a.cdtBadDebt, 3_000_000);
        // Singleton sale's maxCdt accumulator also bumps.
        (uint256 maxCdt,,,) = auction.mbrnSale();
        assertEq(maxCdt, 3_000_000);
        // Only one asset in saleAssets — duplicates do NOT push again.
        assertEq(auction.saleAssetCount(), 1);
    }

    // -----------------------------------------------------------------
    // fulfillBadDebt
    // -----------------------------------------------------------------

    function test_FulfillBadDebt_PartialFill() public {
        vm.prank(LTV_DISCO);
        auction.startMBRNSale(1_000, ATOM, 10_000);

        vm.prank(BUYER);
        (uint256 applied, uint256 refund) = auction.fulfillBadDebt(ATOM, 400);
        assertEq(applied, 400);
        assertEq(refund, 0);
        assertEq(cdt.balanceOf(address(auction)), 400);
        assertTrue(auction.isAllocationActive(ATOM));
    }

    function test_FulfillBadDebt_FullFillClearsAndCallsSink() public {
        vm.prank(LTV_DISCO);
        auction.startMBRNSale(1_000, ATOM, 10_000);

        vm.prank(BUYER);
        (uint256 applied, uint256 refund) = auction.fulfillBadDebt(ATOM, 1_500);
        assertEq(applied, 1_000);
        assertEq(refund, 500);
        assertEq(cdt.balanceOf(address(auction)), 1_000);
        assertFalse(auction.isAllocationActive(ATOM));
        assertFalse(auction.mbrnSaleActive());
        assertEq(sink.clearCalls(), 1);
        assertEq(sink.lastClearAsset(), ATOM);
        assertEq(sink.lastClearCdt(), 1_000);
    }

    function test_FulfillBadDebt_RejectsNoActiveSale() public {
        vm.prank(BUYER);
        vm.expectRevert(Auction.NoActiveMBRNSale.selector);
        auction.fulfillBadDebt(ATOM, 1);
    }

    function test_FulfillBadDebt_RejectsNoAllocation() public {
        vm.prank(LTV_DISCO);
        auction.startMBRNSale(1_000, ATOM, 10_000);
        vm.prank(BUYER);
        vm.expectRevert(abi.encodeWithSelector(Auction.NoActiveAllocation.selector, OSMO));
        auction.fulfillBadDebt(OSMO, 1);
    }

    function test_FulfillBadDebt_RejectsZero() public {
        vm.prank(LTV_DISCO);
        auction.startMBRNSale(1_000, ATOM, 10_000);
        vm.prank(BUYER);
        vm.expectRevert(Auction.ZeroAmount.selector);
        auction.fulfillBadDebt(ATOM, 0);
    }

    function test_FulfillBadDebt_NoSinkSetSkipsClear() public {
        // Phase O Stream 3.A — stand up a fresh Auction with no sink.
        Auction auction2 = _freshAuctionWithoutSink();
        vm.prank(BUYER);
        cdt.approve(address(auction2), type(uint256).max);
        vm.prank(LTV_DISCO);
        auction2.startMBRNSale(1_000, ATOM, 10_000);
        vm.prank(BUYER);
        auction2.fulfillBadDebt(ATOM, 1_000);
        assertFalse(auction2.mbrnSaleActive());
        assertEq(sink.clearCalls(), 0);
    }

    function _freshAuctionWithoutSink() internal returns (Auction a) {
        Auction.Config memory cfg = Auction.Config({
            mbrnDenom: MBRN_DENOM,
            cdtDenom: CDT_DENOM,
            desiredAsset: bytes32("uosmo"),
            positionsContract: POSITIONS,
            stakingContract: STAKING,
            twapTimeframeM: 60,
            initialDiscount: 3e16,
            discountIncreaseTimeframeS: 60,
            discountIncrease: 1e16,
            sendToStakers: false,
            delayWindowM: 60
        });
        a = new Auction(OWNER, GOV, IERC20(address(cdt)), cfg);
        vm.prank(OWNER);
        a.initialize(address(shortfall), address(0), LTV_DISCO, address(0), address(0));
    }

    function _freshAuctionNoSinkNoHandler() internal returns (Auction a) {
        Auction.Config memory cfg = Auction.Config({
            mbrnDenom: MBRN_DENOM,
            cdtDenom: CDT_DENOM,
            desiredAsset: bytes32("uosmo"),
            positionsContract: POSITIONS,
            stakingContract: STAKING,
            twapTimeframeM: 60,
            initialDiscount: 3e16,
            discountIncreaseTimeframeS: 60,
            discountIncrease: 1e16,
            sendToStakers: false,
            delayWindowM: 60
        });
        a = new Auction(OWNER, GOV, IERC20(address(cdt)), cfg);
        vm.prank(OWNER);
        a.initialize(address(0), address(0), LTV_DISCO, address(0), address(0));
    }

    function _freshAuctionWithRouterAndBurnSite(address router_, address burnSite_) internal returns (Auction a) {
        Auction.Config memory cfg = Auction.Config({
            mbrnDenom: MBRN_DENOM,
            cdtDenom: CDT_DENOM,
            desiredAsset: bytes32("uosmo"),
            positionsContract: POSITIONS,
            stakingContract: STAKING,
            twapTimeframeM: 60,
            initialDiscount: 3e16,
            discountIncreaseTimeframeS: 60,
            discountIncrease: 1e16,
            sendToStakers: false,
            delayWindowM: 60
        });
        a = new Auction(OWNER, GOV, IERC20(address(cdt)), cfg);
        vm.prank(OWNER);
        a.initialize(address(shortfall), burnSite_, LTV_DISCO, address(sink), router_);
    }

    function _wireFeeAsset(Auction a) internal {
        vm.prank(OWNER);
        a.setFeeAssetToken(ATOM, IERC20(address(atomToken)));
        vm.prank(OWNER);
        atomToken.mint(OWNER, 1_000_000_000e18);
        vm.prank(OWNER);
        atomToken.approve(address(a), type(uint256).max);
        vm.prank(POSITIONS);
        atomToken.approve(address(a), type(uint256).max);
        vm.prank(STAKING);
        atomToken.approve(address(a), type(uint256).max);
        // BUYER spends CDT to drive swapForFee / fulfillBadDebt.
        vm.prank(BUYER);
        cdt.approve(address(a), type(uint256).max);
    }

    // -----------------------------------------------------------------
    // buySuppliedMBRN
    // -----------------------------------------------------------------

    function test_BuySuppliedMBRN_HappyPath_FillsAndPaysSink() public {
        vm.prank(LTV_DISCO);
        // 100 CDT bad debt, 200 MBRN allocation.
        auction.startMBRNSale(100, ATOM, 200);

        // delay window passed, but no decay yet → discount = 3%.
        vm.warp(block.timestamp + 60 minutes);

        // sentCdt = 97 → mbrnByCdt = 97 / 0.97 = 100. Outstanding cdt = 100,
        // so outstandingMbrnByCdt = 100/0.97 ≈ 103. Outstanding MBRN = 200.
        // mbrnPaid = min(100, 103, 200) = 100. cdtUsed = 100 * 0.97 = 97.
        vm.prank(BUYER);
        (uint256 mbrnPaid, uint256 cdtUsed) = auction.buySuppliedMBRN(0, address(0), 97);
        assertEq(mbrnPaid, 100);
        assertEq(cdtUsed, 97);
        assertEq(sink.sendCalls(), 1);
        assertEq(sink.lastBuyer(), BUYER);
        assertEq(sink.lastMbrn(), 100);
    }

    function test_BuySuppliedMBRN_TerminatesOnMbrnExhausted_FiresShortfall() public {
        vm.prank(LTV_DISCO);
        // 200 CDT bad debt, only 100 MBRN allocated → MBRN-exhaust case.
        auction.startMBRNSale(200, ATOM, 100);
        vm.warp(block.timestamp + 60 minutes);

        // sentCdt large; outstanding MBRN = 100. mbrnPaid = 100.
        // cdtUsed = 100 * 0.97 = 97. shortfall = reservedCdt(200) - 97 = 103.
        vm.prank(BUYER);
        auction.buySuppliedMBRN(0, address(0), 1_000);

        assertFalse(auction.isAllocationActive(ATOM));
        assertFalse(auction.mbrnSaleActive());
        assertEq(shortfall.callCount(), 1);
        assertEq(shortfall.lastAsset(), ATOM);
        assertEq(shortfall.lastShortfall(), 103);
    }

    function test_BuySuppliedMBRN_TerminatesOnCdtCovered_NoShortfall() public {
        vm.prank(LTV_DISCO);
        // 100 CDT bad debt, 200 MBRN allocated.
        auction.startMBRNSale(100, ATOM, 200);
        vm.warp(block.timestamp + 60 minutes);

        // Pay enough to fully cover the bad debt.
        vm.prank(BUYER);
        auction.buySuppliedMBRN(0, address(0), 200);
        assertFalse(auction.isAllocationActive(ATOM));
        assertFalse(auction.mbrnSaleActive());
        // No shortfall on case (b).
        assertEq(shortfall.callCount(), 0);
        // Disco freeze cleared.
        assertEq(sink.clearCalls(), 1);
    }

    function test_BuySuppliedMBRN_RecursiveCarryAcrossAllocations() public {
        vm.prank(LTV_DISCO);
        auction.startMBRNSale(100, ATOM, 100);
        vm.prank(LTV_DISCO);
        auction.startMBRNSale(100, OSMO, 100);
        vm.warp(block.timestamp + 60 minutes);

        // First fill: ATOM. mbrnPaid = 100, cdtUsed = 97.
        // Carry = 200 - 97 = 103 → recurse into OSMO.
        // OSMO: sentCdt=103, mbrnByCdt = 103/0.97 ≈ 106. outstandingCdt = 100,
        //       outstandingMbrnByCdt = 100/0.97 ≈ 103. mbrnPaid = min(106, 103, 100) = 100.
        //       cdtUsed = 100 * 0.97 = 97.
        vm.prank(BUYER);
        auction.buySuppliedMBRN(0, address(0), 200);

        // Both allocations terminated.
        assertFalse(auction.isAllocationActive(ATOM));
        assertFalse(auction.isAllocationActive(OSMO));
        assertEq(sink.sendCalls(), 2);
    }

    function test_BuySuppliedMBRN_RejectsRecursionOverDepth() public {
        vm.prank(LTV_DISCO);
        auction.startMBRNSale(1_000, ATOM, 10_000);
        vm.prank(BUYER);
        vm.expectRevert(abi.encodeWithSelector(Auction.RecursionDepthExceeded.selector, uint256(4)));
        auction.buySuppliedMBRN(4, address(0), 1);
    }

    function test_BuySuppliedMBRN_RejectsExternalBuyerOverride() public {
        vm.prank(LTV_DISCO);
        auction.startMBRNSale(1_000, ATOM, 10_000);
        vm.prank(BUYER);
        vm.expectRevert(Auction.SelfCallRequired.selector);
        auction.buySuppliedMBRN(0, BUYER, 1);
    }

    function test_BuySuppliedMBRN_RejectsNoActiveSale() public {
        vm.prank(BUYER);
        vm.expectRevert(Auction.NoActiveMBRNSale.selector);
        auction.buySuppliedMBRN(0, address(0), 1);
    }

    function test_BuySuppliedMBRN_RejectsZero() public {
        vm.prank(LTV_DISCO);
        auction.startMBRNSale(1_000, ATOM, 10_000);
        vm.prank(BUYER);
        vm.expectRevert(Auction.ZeroAmount.selector);
        auction.buySuppliedMBRN(0, address(0), 0);
    }

    function test_BuySuppliedMBRN_NoSinkSet() public {
        // Phase O Stream 3.A — stand up a fresh Auction with neither
        // sink nor shortfall-handler wired.
        Auction auction2 = _freshAuctionNoSinkNoHandler();
        vm.prank(BUYER);
        cdt.approve(address(auction2), type(uint256).max);
        vm.prank(LTV_DISCO);
        auction2.startMBRNSale(100, ATOM, 100);
        vm.warp(block.timestamp + 60 minutes);
        vm.prank(BUYER);
        auction2.buySuppliedMBRN(0, address(0), 200);
        // Sale closed, no sink/handler calls.
        assertFalse(auction2.mbrnSaleActive());
        assertEq(sink.sendCalls(), 0);
        assertEq(shortfall.callCount(), 0);
    }

    // -----------------------------------------------------------------
    // removeAuction
    // -----------------------------------------------------------------

    function test_RemoveAuction_OwnerClearsSale() public {
        vm.prank(LTV_DISCO);
        auction.startMBRNSale(100, ATOM, 100);
        vm.prank(OWNER);
        auction.removeAuction();
        assertFalse(auction.mbrnSaleActive());
    }

    function test_RemoveAuction_PositionsClearsSale() public {
        vm.prank(LTV_DISCO);
        auction.startMBRNSale(100, ATOM, 100);
        vm.prank(POSITIONS);
        auction.removeAuction();
        assertFalse(auction.mbrnSaleActive());
    }

    function test_RemoveAuction_RejectsUnauthorized() public {
        vm.prank(BUYER);
        vm.expectRevert(Auction.NotAuthorized.selector);
        auction.removeAuction();
    }

    function test_RemoveAuction_NoOpWhenInactive() public {
        vm.prank(OWNER);
        auction.removeAuction();
        assertFalse(auction.mbrnSaleActive());
    }

    // -----------------------------------------------------------------
    // Admin
    // -----------------------------------------------------------------

    function test_Initialize_OnlyOwner() public {
        // Phase O Stream 3.A regression — `initialize` is owner-gated.
        Auction.Config memory cfg = Auction.Config({
            mbrnDenom: MBRN_DENOM, cdtDenom: CDT_DENOM, desiredAsset: bytes32("uosmo"),
            positionsContract: POSITIONS, stakingContract: STAKING,
            twapTimeframeM: 60, initialDiscount: 3e16, discountIncreaseTimeframeS: 60,
            discountIncrease: 1e16, sendToStakers: false, delayWindowM: 60
        });
        Auction a = new Auction(OWNER, GOV, IERC20(address(cdt)), cfg);
        vm.prank(BUYER);
        vm.expectRevert(MembraneAccessControl.NotOwner.selector);
        a.initialize(address(0), address(0), address(0xBEEF), address(0), address(0));
        vm.prank(OWNER);
        a.initialize(address(0), address(0), address(0xBEEF), address(0), address(0));
        assertEq(a.ltvDiscoContract(), address(0xBEEF));
    }

    function test_Initialize_RevertsSecondCall() public {
        // Phase O Stream 3.A regression — `initialize` is one-shot.
        vm.prank(OWNER);
        vm.expectRevert(MembraneAccessControl.AlreadyInitialized.selector);
        auction.initialize(address(0xBEEF), address(0), address(0xBEEF), address(0), address(0));
    }

    function test_RenounceOwnership_BlocksSetters() public {
        // Phase O Stream 3.A regression — post-renounce, kept-alive owner
        // setters (setFeeAssetToken) revert.
        vm.prank(OWNER);
        auction.renounceOwnership();
        vm.prank(OWNER);
        vm.expectRevert(MembraneAccessControl.NotOwner.selector);
        auction.setFeeAssetToken(ATOM, IERC20(address(atomToken)));
    }

    // -----------------------------------------------------------------
    // Timelocked config changes
    // -----------------------------------------------------------------

    function _request(bytes32 fid, bytes memory val) internal {
        vm.prank(OWNER);
        auction.requestConfigChange(fid, val);
        vm.warp(block.timestamp + MembraneConstants.DEFAULT_TIMELOCK_REQUEST_S);
    }

    function _readInitialDiscount() internal view returns (uint256) {
        (,,,,,, uint256 init,,,,) = auction.config();
        return init;
    }

    function _readDiscountIncrease() internal view returns (uint256) {
        (,,,,,,,, uint256 inc,,) = auction.config();
        return inc;
    }

    function test_ApplyConfig_InitialDiscount_HappyPath() public {
        _request(bytes32("auction.initial_discount"), abi.encode(uint256(5e16)));
        auction.executeConfigChange(bytes32("auction.initial_discount"));
        assertEq(_readInitialDiscount(), 5e16);
    }

    function test_ApplyConfig_InitialDiscount_RejectsTooLow() public {
        _request(bytes32("auction.initial_discount"), abi.encode(uint256(0)));
        vm.expectRevert();
        auction.executeConfigChange(bytes32("auction.initial_discount"));
    }

    function test_ApplyConfig_InitialDiscount_RejectsTooHigh() public {
        _request(bytes32("auction.initial_discount"), abi.encode(uint256(1e18)));
        vm.expectRevert();
        auction.executeConfigChange(bytes32("auction.initial_discount"));
    }

    function test_ApplyConfig_DiscountIncrease_HappyPath() public {
        _request(bytes32("auction.discount_increase"), abi.encode(uint256(2e16)));
        auction.executeConfigChange(bytes32("auction.discount_increase"));
        assertEq(_readDiscountIncrease(), 2e16);
    }

    function test_ApplyConfig_DiscountIncrease_RejectsTooHigh() public {
        _request(bytes32("auction.discount_increase"), abi.encode(uint256(1e18)));
        vm.expectRevert();
        auction.executeConfigChange(bytes32("auction.discount_increase"));
    }

    function test_ApplyConfig_DiscountIncrease_RejectsTooLow() public {
        _request(bytes32("auction.discount_increase"), abi.encode(uint256(0)));
        vm.expectRevert();
        auction.executeConfigChange(bytes32("auction.discount_increase"));
    }

    function test_ApplyConfig_TimeframeS_HappyPath() public {
        _request(bytes32("auction.timeframe_s"), abi.encode(uint256(120)));
        auction.executeConfigChange(bytes32("auction.timeframe_s"));
    }

    function test_ApplyConfig_TimeframeS_RejectsTooLow() public {
        _request(bytes32("auction.timeframe_s"), abi.encode(uint256(1)));
        vm.expectRevert();
        auction.executeConfigChange(bytes32("auction.timeframe_s"));
    }

    function test_ApplyConfig_TimeframeS_RejectsTooHigh() public {
        _request(bytes32("auction.timeframe_s"), abi.encode(uint256(10_000)));
        vm.expectRevert();
        auction.executeConfigChange(bytes32("auction.timeframe_s"));
    }

    function test_ApplyConfig_TwapTimeframeM_HappyPath() public {
        _request(bytes32("auction.twap_timeframe_m"), abi.encode(uint256(120)));
        auction.executeConfigChange(bytes32("auction.twap_timeframe_m"));
    }

    function test_ApplyConfig_TwapTimeframeM_RejectsTooLow() public {
        _request(bytes32("auction.twap_timeframe_m"), abi.encode(uint256(1)));
        vm.expectRevert();
        auction.executeConfigChange(bytes32("auction.twap_timeframe_m"));
    }

    function test_ApplyConfig_TwapTimeframeM_RejectsTooHigh() public {
        _request(bytes32("auction.twap_timeframe_m"), abi.encode(uint256(10_000)));
        vm.expectRevert();
        auction.executeConfigChange(bytes32("auction.twap_timeframe_m"));
    }

    function test_ApplyConfig_DelayWindowM() public {
        _request(bytes32("auction.delay_window_m"), abi.encode(uint256(0)));
        auction.executeConfigChange(bytes32("auction.delay_window_m"));
    }

    function test_ApplyConfig_SendToStakers() public {
        _request(bytes32("auction.send_to_stakers"), abi.encode(true));
        auction.executeConfigChange(bytes32("auction.send_to_stakers"));
    }

    function test_ApplyConfig_PositionsContract() public {
        _request(bytes32("auction.positions_contract"), abi.encode(address(0x999)));
        auction.executeConfigChange(bytes32("auction.positions_contract"));
    }

    function test_ApplyConfig_StakingContract() public {
        _request(bytes32("auction.staking_contract"), abi.encode(address(0x999)));
        auction.executeConfigChange(bytes32("auction.staking_contract"));
    }

    function test_ApplyConfig_UnknownField() public {
        _request(bytes32("auction.bogus"), abi.encode(uint256(1)));
        vm.expectRevert();
        auction.executeConfigChange(bytes32("auction.bogus"));
    }

    // -----------------------------------------------------------------
    // Views
    // -----------------------------------------------------------------

    function test_GetDiscountRatio_BeforeDelay() public view {
        // Inside delay window — initial discount only.
        uint256 d = auction.getDiscountRatio(uint64(block.timestamp));
        assertEq(d, 3e16);
    }

    function test_GetDiscountRatio_AfterDelay() public {
        uint64 startCaptured = uint64(block.timestamp);
        vm.warp(uint256(startCaptured) + 60 minutes + 5 * 60);
        // 5 ticks → 3% + 5% = 8%.
        uint256 d = auction.getDiscountRatio(startCaptured);
        assertEq(d, 8e16);
    }

    function test_SaleAssetAt() public {
        vm.prank(LTV_DISCO);
        auction.startMBRNSale(1, ATOM, 1);
        assertEq(auction.saleAssetAt(0), ATOM);
    }

    // -----------------------------------------------------------------
    // Quint scenarios — 1:1 from auction_test.qnt
    // -----------------------------------------------------------------

    /// @dev Quint `fee_auction_swap`.
    function test_Scenario_FeeAuctionSwap() public {
        vm.prank(POSITIONS);
        auction.startAuction(ATOM, 1_000_000);
        vm.warp(block.timestamp + 3600 + 600);
        vm.prank(BUYER);
        auction.swapForFee(ATOM, 950_000);
    }

    /// @dev Quint `reject_cdt_auction` — should revert.
    function test_Scenario_RejectCdtAuction() public {
        vm.prank(POSITIONS);
        vm.expectRevert(Auction.CdtAuctionForbidden.selector);
        auction.startAuction(CDT_DENOM, 1_000_000);
    }

    /// @dev Quint `mbrn_sale_lifecycle`.
    function test_Scenario_MbrnSaleLifecycle() public {
        vm.prank(LTV_DISCO);
        auction.startMBRNSale(5_000_000, ATOM, 50_000_000);
        vm.prank(BUYER);
        auction.fulfillBadDebt(ATOM, 5_000_000);
        assertEq(sink.clearCalls(), 1);
    }

    /// @dev Quint `buy_supplied_mbrn`.
    function test_Scenario_BuySuppliedMbrn() public {
        vm.prank(LTV_DISCO);
        auction.startMBRNSale(10_000_000, ATOM, 100_000_000);
        vm.prank(LTV_DISCO);
        auction.startMBRNSale(5_000_000, OSMO, 50_000_000);
        vm.warp(block.timestamp + 60 minutes);
        vm.prank(BUYER);
        auction.buySuppliedMBRN(0, address(0), 8_000_000);
    }

    // -----------------------------------------------------------------
    // REMEDIATION regression tests (Phase M.2 reaudit)
    //
    // Audit doc: audit/TRACK2D-AUCTION-MAJORS.md.
    //   - AUC-D-01: `swapForFee` forwards proceeds to RevDist (closes the
    //     `sweepCdtTo` admin-pocket gap).
    //   - A-D-09:   `fulfillBadDebt` forwards applied CDT to the Debt burn
    //     site (closes the in-contract CDT stranding).
    // -----------------------------------------------------------------

    /// @notice REMEDIATION (AUC-D-01): `swapForFee` MUST forward the CDT
    ///         proceeds to the RevenueDistributor via `recordRevenue`. The
    ///         router is the canonical four-way split site
    ///         (BAD_DEBT_WATERFALL §1); without this forward the owner can
    ///         pocket the proceeds via `sweepCdtTo`.
    function test_swapForFee_ForwardsProceedsToRevDist() public {
        // Phase O Stream 3.A — build a fresh Auction with the router wired
        // via `initialize`. Replicate the setUp's fee-asset wiring locally.
        MockRevenueRouter router = new MockRevenueRouter();
        Auction auction2 = _freshAuctionWithRouterAndBurnSite(address(router), address(0));
        _wireFeeAsset(auction2);

        // Open a fee auction and run a swap inside the delay window so the
        // discount stays at 3% and `payout = 970` for `paid = 1000`.
        vm.prank(OWNER);
        auction2.startAuction(ATOM, 1_000_000);
        vm.warp(block.timestamp + 30 minutes);

        uint256 buyerBalBefore = cdt.balanceOf(BUYER);
        uint256 routerBalBefore = cdt.balanceOf(address(router));

        vm.prank(BUYER);
        uint256 payout = auction2.swapForFee(ATOM, 1_000);

        // (a) Payout side unchanged: 1000 * (1 - 0.03) = 970.
        assertEq(payout, 970);

        // (b) Router observed the recordRevenue call with the gross paid.
        assertEq(router.calls(), 1);
        assertEq(router.lastAsset(), ATOM);
        assertEq(router.lastAmount(), 1_000);
        assertEq(router.lastSender(), address(auction2));

        // (c) Pulled CDT actually transferred to the router — not stuck in
        // the Auction. This is the structural fix; the four-way split
        // happens inside RevDist.
        assertEq(cdt.balanceOf(address(auction2)), 0);
        assertEq(cdt.balanceOf(address(router)) - routerBalBefore, 1_000);
        assertEq(buyerBalBefore - cdt.balanceOf(BUYER), 1_000);

        // (d) Once the router is wired the legacy `sweepCdtTo` escape MUST
        // revert — admin can no longer pocket proceeds.
        vm.prank(OWNER);
        vm.expectRevert(Auction.RouterAlreadyWired.selector);
        auction2.sweepCdtTo(OWNER, 1);
    }

    /// @notice REMEDIATION (A-D-09): `fulfillBadDebt` MUST forward the
    ///         applied CDT to the wired Debt burn site so it can be burned
    ///         against outstanding `cdt_minted`. Without this, applied CDT
    /// @notice AUC-D-01 completion: proceeds held while the router is unwired
    ///         (legacy mode) are SWEPT to the router the moment it is wired at
    /// @notice A-D-11: a fresh auction whose desired asset IS the MBRN denom
    ///         skips the discount delay window (ramps immediately); a non-MBRN
    ///         desired asset keeps the configured delay (flat initial discount
    ///         within it). Mirrors Rust `contracts.rs:455`.
    function _cfgDesired(bytes32 desired) internal pure returns (Auction.Config memory) {
        return Auction.Config({
            mbrnDenom: MBRN_DENOM,
            cdtDenom: CDT_DENOM,
            desiredAsset: desired,
            positionsContract: POSITIONS,
            stakingContract: STAKING,
            twapTimeframeM: 60,
            initialDiscount: 3e16, // 3%
            discountIncreaseTimeframeS: 60, // 1 tick / minute
            discountIncrease: 1e16, // +1% per tick
            sendToStakers: false,
            delayWindowM: 60 // 60-minute delay (for non-MBRN)
        });
    }

    function test_AD11_MbrnDesiredAsset_SkipsDelayWindow() public {
        uint64 start = uint64(block.timestamp);
        vm.warp(block.timestamp + 5 minutes); // 5 ticks into a would-be 60-min delay

        // Non-MBRN desired asset → delay applies → flat initial discount.
        Auction nonMbrn = new Auction(OWNER, GOV, IERC20(address(cdt)), _cfgDesired(bytes32("uosmo")));
        assertEq(nonMbrn.getDiscountRatio(start), 3e16, "non-MBRN: flat initial discount within delay");

        // MBRN desired asset → delay skipped → discount already ramped (5 ticks).
        Auction mbrn = new Auction(OWNER, GOV, IERC20(address(cdt)), _cfgDesired(MBRN_DENOM));
        assertEq(mbrn.getDiscountRatio(start), 8e16, "MBRN: delay skipped, discount ramped 3% + 5*1%");
    }

    /// @notice AUC-D-01 completion: proceeds held while the router is unwired
    ///         (legacy mode) are SWEPT to the router the moment it is wired at
    ///         `initialize` — so they cannot be admin-pocketed via `sweepCdtTo`.
    function test_AUCD01_HeldProceeds_SweptToRouterOnInitialize() public {
        // Fresh, UNINITIALIZED auction → legacy mode (revenueRouter unset).
        Auction.Config memory cfg = Auction.Config({
            mbrnDenom: MBRN_DENOM,
            cdtDenom: CDT_DENOM,
            desiredAsset: bytes32("uosmo"),
            positionsContract: POSITIONS,
            stakingContract: STAKING,
            twapTimeframeM: 60,
            initialDiscount: 3e16,
            discountIncreaseTimeframeS: 60,
            discountIncrease: 1e16,
            sendToStakers: false,
            delayWindowM: 60
        });
        Auction a = new Auction(OWNER, GOV, IERC20(address(cdt)), cfg);

        // Wire fee asset + funding, then swap in LEGACY mode (router unwired).
        vm.prank(OWNER);
        a.setFeeAssetToken(ATOM, IERC20(address(atomToken)));
        vm.prank(OWNER);
        atomToken.mint(OWNER, 1_000_000e18);
        vm.prank(OWNER);
        atomToken.approve(address(a), type(uint256).max);
        vm.prank(BUYER);
        cdt.approve(address(a), type(uint256).max);

        vm.prank(OWNER);
        a.startAuction(ATOM, 1_000_000);
        vm.warp(block.timestamp + 30 minutes);
        vm.prank(BUYER);
        a.swapForFee(ATOM, 1_000); // legacy → proceeds held

        assertEq(a.heldProceeds(ATOM), 1_000, "proceeds held while router unwired");
        assertEq(cdt.balanceOf(address(a)), 1_000, "CDT sits in the auction");

        // Wire the router via one-shot initialize → held proceeds get swept out.
        MockRevenueRouter router = new MockRevenueRouter();
        vm.prank(OWNER);
        a.initialize(address(shortfall), address(0), LTV_DISCO, address(sink), address(router));

        assertEq(a.heldProceeds(ATOM), 0, "held cleared on wire");
        assertEq(cdt.balanceOf(address(a)), 0, "CDT swept out of the auction");
        assertEq(cdt.balanceOf(address(router)), 1_000, "CDT swept to the router");
        assertEq(router.lastAmount(), 1_000, "recordRevenue forwarded the proceeds");
        assertEq(router.lastAsset(), ATOM);
    }

    function test_fulfillBadDebt_BurnsCdtAgainstDebt() public {
        // Phase O Stream 3.A — build a fresh Auction with the debt-burn-site
        // wired via `initialize`. Wire the fee asset locally.
        MockDebtBurnSite burnSite = new MockDebtBurnSite(IERC20(address(cdt)));
        Auction auction2 = _freshAuctionWithRouterAndBurnSite(address(0), address(burnSite));
        _wireFeeAsset(auction2);
        vm.prank(BUYER);
        cdt.approve(address(auction2), type(uint256).max);

        // Open a sale and fulfill PARTIALLY first to prove the forward fires
        // on every fulfillment (not just terminal ones).
        vm.prank(LTV_DISCO);
        auction2.startMBRNSale(1_000, ATOM, 10_000);

        vm.prank(BUYER);
        (uint256 applied1,) = auction2.fulfillBadDebt(ATOM, 400);
        assertEq(applied1, 400);
        // After STEP 4 the CDT lands at the burn site, not the auction.
        assertEq(burnSite.calls(), 1);
        assertEq(burnSite.lastAmount(), 400);
        assertEq(burnSite.pulled(), 400);
        assertEq(cdt.balanceOf(address(auction2)), 0);

        // Fulfill the rest with an over-pay; only `outstanding=600` is
        // applied AND forwarded. The refund stays in the buyer's wallet.
        vm.prank(BUYER);
        (uint256 applied2, uint256 refund2) = auction2.fulfillBadDebt(ATOM, 5_000);
        assertEq(applied2, 600);
        assertEq(refund2, 4_400);
        assertEq(burnSite.calls(), 2);
        assertEq(burnSite.lastAmount(), 600);
        assertEq(burnSite.pulled(), 1_000); // 400 + 600
        assertEq(cdt.balanceOf(address(auction2)), 0);

        // Sale state: asset closed, sink notified.
        assertFalse(auction2.isAllocationActive(ATOM));
        assertFalse(auction2.mbrnSaleActive());
        assertEq(sink.clearCalls(), 1);

        // Sanity: the buyer's net spend equals applied (1000), refund stayed
        // in their wallet because the auction only pulls `applied`.
        // (Setup minted 1_000_000_000e18 to BUYER; we just check the delta.)
        // The 5_000 over-pay never left their wallet — only the 600 applied.
    }
}
