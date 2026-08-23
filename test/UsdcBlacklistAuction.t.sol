// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {Cdp, IOracleMin} from "../contracts/Cdp.sol";
import {CdpInternal} from "../contracts/lib/CdpInternal.sol";
import {Collateral, IDiscoOracle} from "../contracts/Collateral.sol";
import {Debt} from "../contracts/Debt.sol";
import {SystemDiscounts} from "../contracts/SystemDiscounts.sol";
import {MembraneToken} from "../contracts/lib/Tokenfactory.sol";
import {PositionCustody, IPositionCustody} from "../contracts/lib/PositionCustody.sol";
import {Auction} from "../contracts/Auction.sol";
import {MockFiatToken} from "./mocks/MockFiatToken.sol";
import {
    IRevDistReserveAbsorber,
    ILtvDiscoQueueAuction,
    ITransmuterJuniorAbsorber,
    ITransmuterSeniorAbsorber,
    ITransmuterTrancheView,
    ILiquidationEngine
} from "../contracts/interfaces/IPhaseD.sol";

// ---- minimal cross-organ mocks (prefixed BL_ to avoid cross-file clashes) ----

contract BL_Reserve is IRevDistReserveAbsorber {
    function absorbFromReserve(uint256) external pure returns (uint256) {
        return 0;
    }

    function absorbFromPendingRevenue(bytes32, uint256) external pure returns (uint256) { return 0; }
    function epochRevenueAccumulation(bytes32) external pure returns (uint256) { return 0; }
    function revenueSplit() external pure returns (uint256, uint256, uint256, uint256) { return (0, 0, 0, 0); }
}

contract BL_Disco is ILtvDiscoQueueAuction {
    uint256 public reservedTotal;
    uint256 public capacity = type(uint128).max;

    function queueAuction(bytes32, uint256 residual) external returns (uint256 reservedCdt) {
        reservedCdt = residual > capacity ? capacity : residual;
        capacity -= reservedCdt;
        reservedTotal += reservedCdt;
    }
}

contract BL_Junior is ITransmuterJuniorAbsorber, ITransmuterTrancheView {
    function trancheTotalStaked(bytes32) external pure returns (uint256) {
        return 0;
    }

    function absorbFromJunior(bytes32, uint256) external pure returns (uint256) {
        return 0;
    }
}

contract BL_Senior is ITransmuterSeniorAbsorber {
    function absorbFromSenior(bytes32, uint256 amount) external pure returns (uint256, uint256) {
        return (0, amount);
    }
}

contract BL_Engine is ILiquidationEngine {
    bool public liquidateCalled;
    uint256 public lastLiquidatedPid;

    // Optional armed result so a test can simulate the real engine seizing the
    // non-frozen collateral and leaving the frozen USDC in `remainingAmounts`.
    bool internal _valid;
    uint256 internal _rPid;
    address internal _rOwner;
    uint256 internal _rRepaid;
    bool internal _rFully;
    bytes32[] internal _rDenoms;
    uint256[] internal _rAmounts;

    function armResult(
        uint256 pid,
        address owner_,
        uint256 repaid,
        bool fully,
        bytes32[] memory denoms,
        uint256[] memory amounts
    ) external {
        _valid = true;
        _rPid = pid;
        _rOwner = owner_;
        _rRepaid = repaid;
        _rFully = fully;
        _rDenoms = denoms;
        _rAmounts = amounts;
    }

    function liquidate(uint256 pid, address owner_, address) external {
        this.liquidate(pid, owner_);
    }

    function liquidate(uint256 pid, address) external {
        liquidateCalled = true;
        lastLiquidatedPid = pid;
    }

    function lastLiquidationResult()
        external
        view
        returns (uint256, address, uint256, bool, bool, bytes32[] memory, uint256[] memory)
    {
        return (_rPid, _rOwner, _rRepaid, _rFully, _valid, _rDenoms, _rAmounts);
    }
}

contract BL_DiscoStub is IDiscoOracle {
    mapping(bytes32 => uint256) public ltvs;

    function setLtv(bytes32 a, uint256 v) external {
        ltvs[a] = v;
    }

    function queryAverageLTV(bytes32 a) external view returns (uint256) {
        return ltvs[a];
    }
}

contract BL_Oracle is IOracleMin {
    mapping(bytes32 => uint256) public prices;

    function setPrice(bytes32 a, uint256 p) external {
        prices[a] = p;
    }

    function getPrice(bytes32 a) external view returns (uint256, uint256) {
        return (prices[a], block.timestamp);
    }

    function isPriceSafe(bytes32) external pure returns (bool) {
        return true;
    }
}

contract UsdcBlacklistAuctionTest is Test {
    Cdp internal cdp;
    Collateral internal collateral;
    Debt internal debt;
    SystemDiscounts internal sysd;
    Auction internal auction;
    BL_Oracle internal oracle;
    BL_Disco internal disco;
    BL_Engine internal mEngine;

    MembraneToken internal cdt;
    MembraneToken internal atomToken;
    MockFiatToken internal usdc;
    PositionCustody internal custodyImpl;

    address internal constant OWNER = address(0xA11CE);
    address internal constant GOV = address(0xB0B);
    address internal constant ALICE = address(0x1111);
    address internal constant BOB = address(0x2222);
    address internal constant BUYER = address(0x3333);
    address internal constant TREASURY = address(0x7777);

    bytes32 internal constant ATOM = bytes32("ATOM");
    bytes32 internal constant USDC = bytes32("USDC");
    bytes32 internal constant MBRN = bytes32("MBRN");
    bytes32 internal constant CDT_DENOM = bytes32("CDT");

    function setUp() public {
        // Genesis collateral: ATOM (70% LTV) + USDC (90% LTV), no onboarding window.
        Collateral.AssetParams[] memory genesis = new Collateral.AssetParams[](2);
        genesis[0].denom = ATOM;
        genesis[0].temp_ltv = 7e17;
        genesis[0].max_threshold_to_delay = 95e16;
        genesis[0].oracle_source = address(0xFEED);
        genesis[0].enabled = true;
        genesis[1].denom = USDC;
        genesis[1].temp_ltv = 9e17;
        genesis[1].max_threshold_to_delay = 97e16;
        genesis[1].oracle_source = address(0xFEED);
        genesis[1].enabled = true;

        collateral = new Collateral(OWNER, GOV, genesis);
        BL_DiscoStub discoStub = new BL_DiscoStub();
        discoStub.setLtv(ATOM, 7e17);
        discoStub.setLtv(USDC, 9e17);
        vm.prank(OWNER);
        collateral.initialize(address(discoStub), address(0xD15C0));

        cdt = new MembraneToken("Membrane CDT", "CDT", OWNER);
        atomToken = new MembraneToken("ATOM", "ATOM", OWNER);
        usdc = new MockFiatToken("USD Coin", "USDC");
        custodyImpl = new PositionCustody();

        sysd = new SystemDiscounts(OWNER, GOV);
        oracle = new BL_Oracle();
        oracle.setPrice(ATOM, 1e18);
        oracle.setPrice(USDC, 1e18);

        Debt.Basket memory seeded = Debt.Basket({
            cdt_minted: 1_000_000e18, // seeds the daily mint quota (10% ⇒ 100k)
            pending_revenue: 0,
            debt_cap: 10_000_000e18,
            base_interest_rate: 5e16,
            last_accrued: uint64(block.timestamp),
            circuit_breaker: false,
            distribute_revenue: true
        });
        address predictedCdp = vm.computeCreateAddress(address(this), vm.getNonce(address(this)) + 1);
        debt = new Debt(OWNER, GOV, predictedCdp, IERC20(address(cdt)), seeded, 1e17);

        Cdp.ConstructorParams memory cp;
        cp.owner = OWNER;
        cp.governance = GOV;
        cp.collateral = address(collateral);
        cp.debtContract = address(debt);
        cp.systemDiscounts = address(sysd);
        cp.oracle = address(oracle);
        cp.liqFee = 5e16;
        cp.affiliateFeeMax = 5e16;
        cp.debtMinimum = 1;
        cp.liquidationStatLimit = 100;
        cp.baseInterestRate = 5e16;
        cp.maxAdaptiveRate = 1e18;
        cdp = new Cdp(cp);
        require(address(cdp) == predictedCdp, "cdp prediction");

        // Auction.
        Auction.Config memory cfg = Auction.Config({
            mbrnDenom: MBRN,
            cdtDenom: CDT_DENOM,
            desiredAsset: bytes32("uosmo"),
            positionsContract: address(cdp),
            stakingContract: address(0x2),
            twapTimeframeM: 60,
            initialDiscount: 3e16, // 3%
            discountIncreaseTimeframeS: 60,
            discountIncrease: 1e16, // 1%/tick
            sendToStakers: false,
            delayWindowM: 60
        });
        auction = new Auction(OWNER, GOV, IERC20(address(cdt)), cfg);

        // Roles.
        vm.startPrank(OWNER);
        cdt.grantRole(cdt.MINTER_ROLE(), address(debt));
        cdt.grantRole(cdt.MINTER_ROLE(), OWNER);
        cdt.grantRole(cdt.BURNER_ROLE(), address(cdp));
        atomToken.grantRole(atomToken.MINTER_ROLE(), OWNER);
        debt.initialize(address(0), address(0xDEADBEEF));
        vm.stopPrank();

        BL_Reserve mReserve = new BL_Reserve();
        disco = new BL_Disco();
        BL_Junior mJunior = new BL_Junior();
        BL_Senior mSenior = new BL_Senior();
        mEngine = new BL_Engine();

        vm.startPrank(OWNER);
        cdp.initialize(
            address(auction),
            address(mEngine),
            address(disco),
            address(oracle),
            address(mReserve),
            address(mJunior),
            address(mSenior)
        );
        cdp.registerSupplyCap(ATOM, 10_000_000e18);
        cdp.registerSupplyCap(USDC, 10_000_000e18);
        cdp.setAssetToken(ATOM, address(atomToken));
        cdp.setAssetToken(USDC, address(usdc));
        // USDC blacklist isolation wiring. Phase B: the clone factory lives on
        // Collateral, wired once via `wireCustody` (the CDP + impl).
        collateral.wireCustody(address(cdp), address(custodyImpl));
        cdp.setCustodiedDenom(USDC, true);
        cdp.setProtocolTreasury(TREASURY);
        vm.stopPrank();

        // Auction → CDP blacklist extraction wiring.
        vm.prank(OWNER);
        auction.setCdpBlacklistExtraction(address(cdp));

        // Seed balances.
        vm.startPrank(OWNER);
        atomToken.mint(ALICE, 1_000_000e18);
        atomToken.mint(BOB, 1_000_000e18);
        cdt.mint(BUYER, 1_000_000e18);
        vm.stopPrank();
        usdc.mint(ALICE, 1_000_000e18);
        usdc.mint(BOB, 1_000_000e18);

        vm.startPrank(ALICE);
        atomToken.approve(address(cdp), type(uint256).max);
        cdt.approve(address(cdp), type(uint256).max);
        vm.stopPrank();
        vm.startPrank(BOB);
        atomToken.approve(address(cdp), type(uint256).max);
        vm.stopPrank();
        vm.prank(BUYER);
        cdt.approve(address(auction), type(uint256).max);
    }

    // ---- helpers ----

    function _funds(bytes32 d, uint256 a) internal pure returns (CdpInternal.Fund[] memory f) {
        f = new CdpInternal.Fund[](1);
        f[0] = CdpInternal.Fund({denom: d, amount: a});
    }

    /// @notice Arm the mock engine to report a liquidation that seized ALL the
    ///         non-frozen collateral (only `USDC` remains, at `usdcRemaining`)
    ///         and repaid `repaid` of debt — i.e. the frozen USDC is preserved in
    ///         `remainingAmounts`, mirroring how the real engine prices it at 0.
    function _armEngineSeizesAtom(uint256 pid, uint256 usdcRemaining, uint256 repaid) internal {
        bytes32[] memory rd = new bytes32[](1);
        rd[0] = USDC;
        uint256[] memory ra = new uint256[](1);
        ra[0] = usdcRemaining;
        mEngine.armResult(pid, ALICE, repaid, false, rd, ra);
    }

    /// @notice Open a position for `user` holding `usdcAmt` USDC (in its clone)
    ///         plus a dust ATOM seed used only to create the position, then
    ///         optionally remove the seed for a USDC-only position.
    function _openUsdcPosition(address user, uint256 usdcAmt, bool usdcOnly) internal returns (uint256 pid, address clone) {
        vm.startPrank(user);
        pid = cdp.deposit(0, user, _funds(ATOM, 1e18)); // seed creates the position
        // Phase B UNIFORM flow: approve the Cdp (not the clone); the USDC deposit
        // lands in the pool and is promoted into the clone across the $5 floor.
        usdc.approve(address(cdp), type(uint256).max);
        cdp.deposit(pid, user, _funds(USDC, usdcAmt));
        clone = cdp.usdcCustodyOf(pid); // read the clone back post-promote
        if (usdcOnly) {
            cdp.withdraw(pid, _funds(ATOM, 1e18)); // remove the seed → USDC-only
        }
        vm.stopPrank();
    }

    // ============================================================
    // Custody isolation
    // ============================================================

    function test_Custody_DepositRoutesToClone() public {
        (uint256 pid, address clone) = _openUsdcPosition(ALICE, 100e18, false);
        assertEq(usdc.balanceOf(clone), 100e18, "usdc in clone");
        assertEq(usdc.balanceOf(address(cdp)), 0, "no usdc at cdp");
        assertEq(cdp.usdcCustodyOf(pid), clone, "registry set");
        assertEq(IPositionCustody(clone).cdp(), address(cdp), "clone cdp");
    }

    function test_Custody_WithdrawPullsFromClone() public {
        (uint256 pid, address clone) = _openUsdcPosition(ALICE, 100e18, false);
        uint256 before = usdc.balanceOf(ALICE);
        vm.prank(ALICE);
        cdp.withdraw(pid, _funds(USDC, 40e18));
        assertEq(usdc.balanceOf(clone), 60e18, "clone reduced");
        assertEq(usdc.balanceOf(ALICE) - before, 40e18, "alice received");
    }

    function test_Custody_BlacklistIsolatesOnePosition() public {
        (uint256 pidA, address cloneA) = _openUsdcPosition(ALICE, 100e18, false);
        (uint256 pidB, address cloneB) = _openUsdcPosition(BOB, 100e18, false);

        // Circle blacklists position A's clone only.
        usdc.blacklist(cloneA);
        assertTrue(cdp.isUsdcCloneBlacklisted(pidA), "A frozen");
        assertFalse(cdp.isUsdcCloneBlacklisted(pidB), "B free");

        // A's USDC withdraw reverts; B's succeeds; both ATOM withdraws succeed.
        vm.prank(ALICE);
        vm.expectRevert();
        cdp.withdraw(pidA, _funds(USDC, 10e18));

        vm.prank(BOB);
        cdp.withdraw(pidB, _funds(USDC, 10e18));
        assertEq(usdc.balanceOf(cloneB), 90e18, "B clone drained");

        vm.prank(ALICE);
        cdp.withdraw(pidA, _funds(ATOM, 1e18));
        vm.prank(BOB);
        cdp.withdraw(pidB, _funds(ATOM, 1e18));
    }

    // ============================================================
    // Phase B — $5 custody floor + clone free-list
    // ============================================================
    // USDC price is 1e18 (== $1), so custodied USD value == USDC amount / 1e18
    // dollars, and the floor is CUSTODY_VALUE_FLOOR == 5e18 ($5).

    function test_Custody_PromoteOnCrossing_MigratesPreExisting() public {
        // Sub-floor USDC deposit sits POOLED (no clone minted yet).
        vm.startPrank(ALICE);
        usdc.approve(address(cdp), type(uint256).max);
        uint256 pid = cdp.deposit(0, ALICE, _funds(USDC, 4e18)); // $4 < $5
        vm.stopPrank();
        assertEq(cdp.usdcCustodyOf(pid), address(0), "below floor: no clone");
        assertEq(usdc.balanceOf(address(cdp)), 4e18, "below floor: pooled at cdp");

        // A second deposit crosses the floor: the position promotes and the
        // PRE-EXISTING pooled $4 migrates into the clone with the new $2.
        vm.prank(ALICE);
        cdp.deposit(pid, ALICE, _funds(USDC, 2e18)); // total $6 >= $5
        address clone = cdp.usdcCustodyOf(pid);
        assertTrue(clone != address(0), "promoted: clone minted");
        assertEq(usdc.balanceOf(clone), 6e18, "all custodied collateral migrated to clone");
        assertEq(usdc.balanceOf(address(cdp)), 0, "pool drained on promote");
    }

    function test_Custody_DemoteOnCrossing_SweepsAndReleases() public {
        vm.startPrank(ALICE);
        usdc.approve(address(cdp), type(uint256).max);
        uint256 pid = cdp.deposit(0, ALICE, _funds(USDC, 10e18)); // promotes ($10)
        vm.stopPrank();
        address clone = cdp.usdcCustodyOf(pid);
        assertTrue(clone != address(0), "promoted");
        assertEq(usdc.balanceOf(clone), 10e18, "clone holds all USDC");
        assertEq(collateral.custodyFreeListLength(), 0, "free-list empty pre-demote");

        // Withdraw down to $4 (< $5): the withdrawal exits the clone, then the
        // residual is swept back into the pool and the clone is released.
        uint256 before = usdc.balanceOf(ALICE);
        vm.prank(ALICE);
        cdp.withdraw(pid, _funds(USDC, 6e18)); // remaining $4 < floor
        assertEq(usdc.balanceOf(ALICE) - before, 6e18, "withdrew 6");
        assertEq(cdp.usdcCustodyOf(pid), address(0), "demoted: clone detached from position");
        assertEq(usdc.balanceOf(clone), 0, "clone fully drained by sweep");
        assertEq(usdc.balanceOf(address(cdp)), 4e18, "residual swept back into the pool");
        assertEq(collateral.custodyFreeListLength(), 1, "released clone on the free-list");
    }

    function test_Custody_RecyclesReleasedClone() public {
        // Position A promotes then fully exits → its clone lands on the free-list.
        vm.startPrank(ALICE);
        usdc.approve(address(cdp), type(uint256).max);
        uint256 pidA = cdp.deposit(0, ALICE, _funds(USDC, 10e18));
        vm.stopPrank();
        address cloneA = cdp.usdcCustodyOf(pidA);
        vm.prank(ALICE);
        cdp.withdraw(pidA, _funds(USDC, 10e18)); // fully out → demote + release
        assertEq(cdp.usdcCustodyOf(pidA), address(0), "A demoted");
        assertEq(collateral.custodyFreeListLength(), 1, "A's clone recyclable");

        // Position B promotes → it REUSES A's released clone address.
        vm.startPrank(BOB);
        usdc.approve(address(cdp), type(uint256).max);
        uint256 pidB = cdp.deposit(0, BOB, _funds(USDC, 10e18));
        vm.stopPrank();
        address cloneB = cdp.usdcCustodyOf(pidB);
        assertEq(cloneB, cloneA, "B recycled A's released clone");
        assertEq(collateral.custodyFreeListLength(), 0, "free-list drained by recycle");
        assertEq(usdc.balanceOf(cloneB), 10e18, "B's USDC now in the recycled clone");
    }

    function test_Custody_DetachRemovesFromCirculation() public {
        // Drive the SOLD blacklist-auction path: the clone is DETACHed to buyer.
        (uint256 pid, address clone) = _openUsdcPosition(ALICE, 100e18, true);
        vm.prank(ALICE);
        cdp.increaseDebt(pid, USDC, 50e18);
        usdc.blacklist(clone);
        cdp.liquidate(pid, ALICE);
        auction.startBlacklistAuction(pid);
        vm.prank(BUYER);
        auction.settleBlacklistAuction(pid);

        assertEq(IPositionCustody(clone).owner(), BUYER, "clone detached to buyer");
        assertEq(cdp.usdcCustodyOf(pid), address(0), "custody mapping cleared");
        // A DETACHED clone is NEVER released to the free-list.
        assertEq(collateral.custodyFreeListLength(), 0, "detached clone not recyclable");

        // A fresh position mints a NEW clone, never the detached one.
        vm.startPrank(BOB);
        usdc.approve(address(cdp), type(uint256).max);
        uint256 pid2 = cdp.deposit(0, BOB, _funds(USDC, 10e18));
        vm.stopPrank();
        address clone2 = cdp.usdcCustodyOf(pid2);
        assertTrue(clone2 != address(0), "new clone minted");
        assertTrue(clone2 != clone, "never re-issues the detached clone");
    }

    function test_Custody_SubFloorStaysPooled_BlacklistNoOp() public {
        vm.startPrank(ALICE);
        usdc.approve(address(cdp), type(uint256).max);
        uint256 pid = cdp.deposit(0, ALICE, _funds(USDC, 3e18)); // $3 < $5
        vm.stopPrank();
        assertEq(cdp.usdcCustodyOf(pid), address(0), "stays pooled below floor");
        assertEq(usdc.balanceOf(address(cdp)), 3e18, "dust in the shared pool");

        // A pooled position has NO clone, so every clone-blacklist view no-ops.
        assertFalse(cdp.isUsdcCloneBlacklisted(pid), "no clone => not frozen");
        assertFalse(cdp.isCloneBlacklisted(pid, USDC), "no clone => not frozen (per-denom)");

        // Blacklisting the shared pool does NOT make the pooled position read as
        // frozen — the probe is keyed on the (absent) clone, not the pool.
        usdc.blacklist(address(cdp));
        assertFalse(cdp.isUsdcCloneBlacklisted(pid), "pool blacklist does not freeze a pooled position");

        // The auction extraction entrypoints revert with the clear NoUsdcCustody
        // error: a pooled position simply has no clone to auction.
        vm.prank(address(auction));
        vm.expectRevert(abi.encodeWithSelector(Cdp.NoUsdcCustody.selector, pid));
        cdp.extractFrozenUsdc(pid, BUYER, 0, ALICE);

        vm.prank(address(auction));
        vm.expectRevert(abi.encodeWithSelector(Cdp.NoUsdcCustody.selector, pid));
        cdp.routeFrozenToBadDebt(pid);
    }

    function test_Custody_FloorEvaluatedOnlyAtActionTime() public {
        vm.startPrank(ALICE);
        usdc.approve(address(cdp), type(uint256).max);
        uint256 pid = cdp.deposit(0, ALICE, _funds(USDC, 10e18)); // promotes ($10)
        vm.stopPrank();
        address clone = cdp.usdcCustodyOf(pid);
        assertTrue(clone != address(0), "promoted");

        // USDC value collapses far below the floor. With NO action taken, custody
        // is NOT re-evaluated — the position stays isolated.
        oracle.setPrice(USDC, 1); // ~$0 value now
        assertEq(cdp.usdcCustodyOf(pid), clone, "no action => custody unchanged despite drift");
        assertEq(usdc.balanceOf(clone), 10e18, "funds still in the clone");
    }

    function test_Custody_FrozenCloneDemoteSkipped() public {
        vm.startPrank(ALICE);
        usdc.approve(address(cdp), type(uint256).max);
        uint256 pid = cdp.deposit(0, ALICE, _funds(USDC, 10e18)); // promotes ($10)
        vm.stopPrank();
        address clone = cdp.usdcCustodyOf(pid);
        usdc.blacklist(clone); // Circle freezes the clone

        // Drop USDC value below the floor, then take an action (a tiny
        // non-custodied ATOM deposit) that triggers reconciliation. The position
        // now WANTS to demote, but a FROZEN clone cannot be swept — so demote is
        // SKIPPED and the clone stays attached for the blacklist-auction path.
        oracle.setPrice(USDC, 1); // USDC value ~ $0
        vm.prank(ALICE);
        cdp.deposit(pid, ALICE, _funds(ATOM, 1e18)); // total ~ $1 < $5 → would demote

        assertEq(cdp.usdcCustodyOf(pid), clone, "frozen clone NOT demoted");
        assertEq(usdc.balanceOf(clone), 10e18, "frozen USDC preserved in the clone");
        assertEq(collateral.custodyFreeListLength(), 0, "frozen clone never released");
    }

    // ============================================================
    // Blacklist auction — SOLD path
    // ============================================================

    function test_Auction_SoldPath() public {
        (uint256 pid, address clone) = _openUsdcPosition(ALICE, 100e18, true);
        vm.prank(ALICE);
        cdp.increaseDebt(pid, USDC, 50e18); // borrow 50 CDT against USDC

        usdc.blacklist(clone);

        // Start the auction (permissionless, on-chain gated).
        auction.startBlacklistAuction(pid);
        uint256 price = auction.blacklistAuctionPrice(pid);
        assertEq(price, 97e18, "3% discount on 100 face"); // (1 - 0.03) * 100

        uint256 aliceCdtBefore = cdt.balanceOf(ALICE);
        uint256 creditBefore = cdp.creditMinted();

        vm.prank(BUYER);
        auction.settleBlacklistAuction(pid);

        // Debt fully repaid (50), excess (47) to ALICE; USDC removed; clone → BUYER.
        assertEq(cdp.positionDebt(pid), 0, "debt cleared");
        assertEq(cdt.balanceOf(ALICE) - aliceCdtBefore, 47e18, "excess to owner");
        assertEq(creditBefore - cdp.creditMinted(), 50e18, "creditMinted reduced by repaid");
        assertEq(cdp.usdcCustodyOf(pid), address(0), "registry cleared");
        assertEq(IPositionCustody(clone).owner(), BUYER, "clone owned by buyer");
        assertTrue(IPositionCustody(clone).detached(), "clone detached");

        // Buyer can claim once Circle un-freezes.
        vm.prank(BUYER);
        vm.expectRevert();
        IPositionCustody(clone).claim(address(usdc), BUYER, 100e18); // still frozen
        usdc.unBlacklist(clone);
        vm.prank(BUYER);
        IPositionCustody(clone).claim(address(usdc), BUYER, 100e18);
        assertEq(usdc.balanceOf(BUYER), 100e18, "buyer got frozen usdc");
    }

    // ============================================================
    // Blacklist auction — UNSOLD → bad-debt → protocol
    // ============================================================

    function test_Auction_UnsoldRoutesToBadDebtAndProtocol() public {
        (uint256 pid, address clone) = _openUsdcPosition(ALICE, 100e18, true);
        vm.prank(ALICE);
        cdp.increaseDebt(pid, USDC, 50e18);

        usdc.blacklist(clone);
        auction.startBlacklistAuction(pid);

        // No buyer; let it expire.
        vm.warp(block.timestamp + auction.blacklistAuctionDuration() + 1);

        uint256 reservedBefore = disco.reservedTotal();
        auction.concludeUnsoldBlacklistAuction(pid);

        // Position routed to bad debt + closed; clone handed to the protocol.
        // Queued debt = 50 principal + ~7d accrued interest (≈50.5).
        uint256 queued = disco.reservedTotal() - reservedBefore;
        assertGe(queued, 50e18, "debt (principal+interest) queued to cascade");
        assertApproxEqRel(queued, 50e18, 0.02e18, "queued within 2% of principal");
        assertEq(cdp.usdcCustodyOf(pid), address(0), "registry cleared");
        assertEq(IPositionCustody(clone).owner(), TREASURY, "clone to protocol");
        (,, uint256 pi,, uint256 clen,) = cdp.position(pid);
        assertEq(clen, 0, "collateral removed");
        assertEq(pi, 0, "no pending interest");

        // Protocol recovers the USDC once un-frozen.
        usdc.unBlacklist(clone);
        vm.prank(TREASURY);
        IPositionCustody(clone).claim(address(usdc), TREASURY, 100e18);
        assertEq(usdc.balanceOf(TREASURY), 100e18, "protocol recovered usdc");
    }

    // ============================================================
    // Liquidation freeze-awareness
    // ============================================================

    function test_Liquidate_RegularFirst_LeavesFrozenResidualForAuction() public {
        // 10 ATOM + 100 USDC backing 50 debt: at-risk once USDC is valued at 0.
        // Liquidation runs the engine over the NON-frozen ATOM first (bypassing
        // the frozen USDC) and leaves the position OPEN holding only the frozen
        // USDC + residual debt — to be resolved by the auction next.
        vm.startPrank(ALICE);
        uint256 pid = cdp.deposit(0, ALICE, _funds(ATOM, 10e18));
        usdc.approve(address(cdp), type(uint256).max);
        cdp.deposit(pid, ALICE, _funds(USDC, 100e18));
        address clone = cdp.usdcCustodyOf(pid);
        cdp.increaseDebt(pid, USDC, 50e18);
        vm.stopPrank();
        usdc.blacklist(clone);

        // Simulate the engine seizing the non-frozen ATOM and leaving the frozen
        // USDC in `remainingAmounts` (priced 0, untouched) at full amount.
        _armEngineSeizesAtom(pid, 100e18, 10e18);
        cdp.liquidate(pid, ALICE);

        assertTrue(mEngine.liquidateCalled(), "non-frozen ATOM ran through the engine");
        assertEq(mEngine.lastLiquidatedPid(), pid, "engine saw this position");
        // Position stays open, now USDC-only, frozen USDC still in its clone.
        (,,,, uint256 clen,) = cdp.position(pid);
        assertEq(clen, 1, "only the frozen USDC remains");
        assertEq(usdc.balanceOf(clone), 100e18, "frozen USDC still custodied (not yet to protocol)");
        assertEq(cdp.usdcCustodyOf(pid), clone, "clone still attached to the position");
        assertGt(cdp.positionDebt(pid), 0, "residual debt carried against frozen USDC");
    }

    function test_Pipeline_LiquidateThenAuctionThenBadDebt() public {
        // Full ordering: regular liquidation → auction (unsold) → bad debt.
        vm.startPrank(ALICE);
        uint256 pid = cdp.deposit(0, ALICE, _funds(ATOM, 10e18));
        usdc.approve(address(cdp), type(uint256).max);
        cdp.deposit(pid, ALICE, _funds(USDC, 100e18));
        address clone = cdp.usdcCustodyOf(pid);
        cdp.increaseDebt(pid, USDC, 50e18);
        vm.stopPrank();
        usdc.blacklist(clone);

        // 1) regular liquidation first (engine seizes ATOM, leaves frozen USDC)
        _armEngineSeizesAtom(pid, 100e18, 10e18);
        cdp.liquidate(pid, ALICE);
        // 2) auction the frozen USDC
        auction.startBlacklistAuction(pid);
        vm.warp(block.timestamp + auction.blacklistAuctionDuration() + 1);
        // 3) unsold → bad debt + USDC to protocol
        uint256 reservedBefore = disco.reservedTotal();
        auction.concludeUnsoldBlacklistAuction(pid);
        assertGt(disco.reservedTotal() - reservedBefore, 0, "residual debt routed to cascade");
        assertEq(IPositionCustody(clone).owner(), TREASURY, "frozen USDC to protocol");
    }

    function test_Pipeline_LiquidateThenAuctionSold() public {
        vm.startPrank(ALICE);
        uint256 pid = cdp.deposit(0, ALICE, _funds(ATOM, 10e18));
        usdc.approve(address(cdp), type(uint256).max);
        cdp.deposit(pid, ALICE, _funds(USDC, 100e18));
        address clone = cdp.usdcCustodyOf(pid);
        cdp.increaseDebt(pid, USDC, 50e18);
        vm.stopPrank();
        usdc.blacklist(clone);

        cdp.liquidate(pid, ALICE); // regular liquidation first (residual debt ~50)
        auction.startBlacklistAuction(pid);

        vm.prank(BUYER);
        auction.settleBlacklistAuction(pid); // buyer pays, repays residual debt
        assertEq(cdp.positionDebt(pid), 0, "residual debt repaid by auction proceeds");
        assertEq(IPositionCustody(clone).owner(), BUYER, "frozen USDC to buyer");
    }

    function test_Liquidate_SolventAtZero_NotLiquidatable() public {
        // 100 ATOM + 100 USDC backing 50 debt — ATOM alone covers it even with
        // USDC valued at 0, so the protocol isn't at risk: not liquidatable.
        vm.startPrank(ALICE);
        uint256 pid = cdp.deposit(0, ALICE, _funds(ATOM, 100e18));
        usdc.approve(address(cdp), type(uint256).max);
        cdp.deposit(pid, ALICE, _funds(USDC, 100e18));
        address clone = cdp.usdcCustodyOf(pid);
        cdp.increaseDebt(pid, ATOM, 50e18);
        vm.stopPrank();
        usdc.blacklist(clone);

        vm.expectRevert(abi.encodeWithSelector(Cdp.InsolventAfterAction.selector));
        cdp.liquidate(pid, ALICE);
    }

    function test_Auction_StartRevertsWhenNotBlacklisted() public {
        (uint256 pid,) = _openUsdcPosition(ALICE, 100e18, true);
        vm.expectRevert(abi.encodeWithSelector(Auction.UsdcNotBlacklisted.selector, pid));
        auction.startBlacklistAuction(pid);
    }
}
