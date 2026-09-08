// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {Cdp, IOracleMin} from "../contracts/Cdp.sol";
import {CdpInternal} from "../contracts/lib/CdpInternal.sol";
import {Collateral} from "../contracts/Collateral.sol";
import {Debt} from "../contracts/Debt.sol";
import {SystemDiscounts} from "../contracts/SystemDiscounts.sol";
import {MembraneToken} from "../contracts/lib/Tokenfactory.sol";
import {PositionCustody} from "../contracts/lib/PositionCustody.sol";
import {MembraneDeploymentDefaults} from "../contracts/lib/DeploymentDefaults.sol";
import {MockFiatToken} from "./mocks/MockFiatToken.sol";
import {IRevDistReserveAbsorber} from "../contracts/interfaces/IPhaseD.sol";

// ---- minimal cross-organ mocks (CFR_ prefix avoids cross-file clashes) ----

contract CFR_Oracle is IOracleMin {
    mapping(bytes32 => uint256) public prices;
    mapping(bytes32 => uint8) public failureMode;

    function setFailureMode(bytes32 asset, uint8 mode) external {
        failureMode[asset] = mode;
    }

    function setPrice(bytes32 a, uint256 p) external {
        prices[a] = p;
    }

    function getPrice(bytes32 a) external view returns (uint256, uint256) {
        require(failureMode[a] != 1, "oracle unavailable");
        return (prices[a], block.timestamp);
    }

    function isPriceSafe(bytes32 a) external view returns (bool) {
        require(failureMode[a] != 3, "safety unavailable");
        return failureMode[a] != 2;
    }
}

contract CFR_Reserve is IRevDistReserveAbsorber {
    function absorbFromReserve(uint256) external pure returns (uint256) { return 0; }
    function absorbFromPendingRevenue(bytes32, uint256) external pure returns (uint256) { return 0; }
    function epochRevenueAccumulation(bytes32) external pure returns (uint256) { return 0; }
    function revenueSplit() external pure returns (uint256, uint256, uint256, uint256) { return (0, 0, 0, 0); }
}

contract CFR_SellWall {
    uint256 public sold;
    function sellToCdt(address token, uint256 amount, uint256) external returns (uint256) {
        require(IERC20(token).balanceOf(address(this)) >= sold + amount, "missing collateral");
        sold += amount;
        return 0;
    }
}

/// @title  CustodyFloorRecyclingTest
/// @notice Phase-B custody economics: the `CUSTODY_VALUE_FLOOR` promote/demote
///         pair and the `Collateral` clone free-list.
/// @dev    DELIBERATELY A SEPARATE FILE from `test/UsdcBlacklistAuction.t.sol`.
///         That file sits one assertion away from a solc ICE under `via_ir`
///         ("Tag too large for reserved space"), so new custody coverage lands
///         here instead of growing it.
///
///         The fixture wires custody through `Collateral.wireCustody`, which is
///         what activates the recycler; the sibling file deliberately exercises
///         the `setUsdcCustodyImpl`-only path where the CDP mints locally, so
///         between them BOTH branches of `Cdp._mintOrRecycleClone` are covered.
///
///         USDC is priced at 1e18 (== $1) throughout, so a position's custodied
///         USD value is just its USDC amount, and the floor
///         (`CUSTODY_VALUE_FLOOR` == 5e18) reads directly as $5.
contract CustodyFloorRecyclingTest is Test {
    Cdp internal cdp;
    Collateral internal collateral;
    Debt internal debt;
    SystemDiscounts internal sysd;
    CFR_Oracle internal oracle;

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
    /// @dev Plain EOA standing in for the Auction — `Cdp.onlyAuction` is a bare
    ///      `msg.sender == auctionContract` check, so no contract is needed to
    ///      drive the extraction entrypoints' revert paths.
    address internal constant AUCTION = address(0x4444);
    address internal constant ENGINE = address(0x5555);

    bytes32 internal constant ATOM = bytes32("ATOM");
    bytes32 internal constant USDC = bytes32("USDC");

    function setUp() public {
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
        vm.prank(OWNER);
        collateral.initialize(address(0), address(0xD15C0));

        cdt = new MembraneToken("Membrane CDT", "CDT", OWNER);
        atomToken = new MembraneToken("ATOM", "ATOM", OWNER);
        usdc = new MockFiatToken("USD Coin", "USDC");
        custodyImpl = new PositionCustody();

        sysd = new SystemDiscounts(OWNER, GOV);
        oracle = new CFR_Oracle();
        oracle.setPrice(ATOM, 1e18);
        oracle.setPrice(USDC, 1e18);

        Debt.Basket memory seeded = Debt.Basket({
            cdt_minted: 1_000_000e18,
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

        CFR_Reserve reserve = new CFR_Reserve();

        vm.startPrank(OWNER);
        cdt.grantRole(cdt.MINTER_ROLE(), address(debt));
        cdt.grantRole(cdt.BURNER_ROLE(), address(cdp));
        atomToken.grantRole(atomToken.MINTER_ROLE(), OWNER);
        debt.initialize(address(0), address(0xDEADBEEF));

        cdp.initialize(AUCTION, ENGINE, address(0), address(oracle), address(reserve), address(0), address(0));
        cdp.registerSupplyCap(ATOM, 10_000_000e18);
        cdp.registerSupplyCap(USDC, 10_000_000e18);
        cdp.setAssetToken(ATOM, address(atomToken));
        cdp.setAssetToken(USDC, address(usdc));
        cdp.setUsdcCustodyImpl(address(custodyImpl));
        cdp.setCustodiedDenom(USDC, true);
        cdp.setProtocolTreasury(TREASURY);

        // Activate the recycler: with Collateral wired as the clone factory,
        // `Cdp._mintOrRecycleClone` routes through `acquireClone` instead of
        // minting locally.
        collateral.wireCustody(address(cdp), address(custodyImpl));

        atomToken.mint(ALICE, 1_000_000e18);
        atomToken.mint(BOB, 1_000_000e18);
        vm.stopPrank();

        usdc.mint(ALICE, 1_000_000e18);
        usdc.mint(BOB, 1_000_000e18);
    }

    // ---- helpers ----

    function _funds(bytes32 d, uint256 a) internal pure returns (CdpInternal.Fund[] memory f) {
        f = new CdpInternal.Fund[](1);
        f[0] = CdpInternal.Fund({denom: d, amount: a});
    }

    // ============================================================
    // Phase B — the $5 custody floor
    // ============================================================

    /// @notice Crossing the floor promotes AND drags the already-pooled balance
    ///         into the clone. Migrating the pre-existing funds is the whole
    ///         point: what accumulated below the floor is exactly what now needs
    ///         isolating, so leaving it pooled would defeat the design.
    function test_Custody_PromoteOnCrossing_MigratesPreExisting() public {
        // Sub-floor USDC deposit sits POOLED — note ALICE approves the CDP, not
        // a clone: below the floor there is no clone to approve.
        vm.startPrank(ALICE);
        usdc.approve(address(cdp), type(uint256).max);
        uint256 pid = cdp.deposit(0, ALICE, _funds(USDC, 4e18)); // $4 < $5
        vm.stopPrank();
        assertEq(cdp.usdcCustodyOf(pid), address(0), "below floor: no clone");
        assertEq(usdc.balanceOf(address(cdp)), 4e18, "below floor: pooled at cdp");

        // A second deposit crosses the floor: the position promotes and the
        // PRE-EXISTING pooled $4 migrates into the clone alongside the new $2.
        vm.prank(ALICE);
        cdp.deposit(pid, ALICE, _funds(USDC, 2e18)); // total $6 >= $5
        address clone = cdp.usdcCustodyOf(pid);
        assertTrue(clone != address(0), "promoted: clone acquired");
        assertEq(usdc.balanceOf(clone), 6e18, "all custodied collateral migrated to clone");
        assertEq(usdc.balanceOf(address(cdp)), 0, "pool drained on promote");
    }

    /// @notice A drained clone is recycled to the NEXT position rather than a
    ///         fresh one being minted. EIP-6780 makes a clone impossible to
    ///         destroy, so without this the contract count would ratchet with
    ///         cumulative positions instead of concurrent ones.
    function test_Custody_RecyclesReleasedClone() public {
        // Position A promotes, then fully exits → its clone lands on the free-list.
        vm.startPrank(ALICE);
        usdc.approve(address(cdp), type(uint256).max);
        uint256 pidA = cdp.deposit(0, ALICE, _funds(USDC, 10e18));
        vm.stopPrank();
        address cloneA = cdp.usdcCustodyOf(pidA);
        assertTrue(cloneA != address(0), "A promoted");
        assertEq(collateral.custodyFreeListLength(), 0, "free-list empty pre-demote");

        vm.prank(ALICE);
        cdp.withdraw(pidA, _funds(USDC, 10e18)); // fully out → demote + release
        assertEq(cdp.usdcCustodyOf(pidA), address(0), "A demoted");
        assertEq(usdc.balanceOf(cloneA), 0, "A's clone fully drained");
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

    /// @notice Sub-floor dust stays pooled, mints no clone, and blacklisting the
    ///         SHARED POOL does not make that position read as frozen.
    /// @dev    ADAPTED FROM `feat/custody-phase-b`. That branch also asserted
    ///         `routeFrozenToBadDebt` reverts `NoUsdcCustody` for a pooled
    ///         position. This branch DELIBERATELY removed the clone requirement
    ///         from that entrypoint (the zero-face-value escape — a destroyed
    ///         balance or a pooled sub-floor position has nothing to detach, and
    ///         previously had no write-off path at all), so the expected failure
    ///         is now `PositionNotFrozen`: the freeze predicate, not the missing
    ///         clone, is what stops this healthy position. `extractFrozenCollateral`
    ///         still requires a clone, because it must hand one to a winner.
    function test_Custody_SubFloorStaysPooled_BlacklistNoOp() public {
        vm.startPrank(ALICE);
        usdc.approve(address(cdp), type(uint256).max);
        uint256 pid = cdp.deposit(0, ALICE, _funds(USDC, 3e18)); // $3 < $5
        vm.stopPrank();
        assertEq(cdp.usdcCustodyOf(pid), address(0), "stays pooled below floor");
        assertEq(usdc.balanceOf(address(cdp)), 3e18, "dust in the shared pool");
        assertEq(collateral.custodyFreeListLength(), 0, "no clone was ever minted");

        // A pooled position has NO clone, so every clone-blacklist view no-ops.
        assertFalse(cdp.isUsdcCloneBlacklisted(pid), "no clone => not frozen");
        assertFalse(cdp.isCloneBlacklisted(pid, USDC), "no clone => not frozen (per-denom)");

        // Blacklisting the shared pool does NOT make the pooled position read as
        // frozen — for a CUSTODIED denom the probe is keyed on the (absent)
        // clone, never on the pool. Otherwise one issuer action against the CDP
        // would flip every sub-floor position to auctionable at once.
        usdc.blacklist(address(cdp));
        assertFalse(cdp.isUsdcCloneBlacklisted(pid), "pool blacklist does not freeze a pooled position");
        assertFalse(cdp.isCloneBlacklisted(pid, USDC), "pool blacklist does not freeze it per-denom");

        // Extraction still demands a clone: there is nothing to detach to a winner.
        vm.prank(AUCTION);
        vm.expectRevert(abi.encodeWithSelector(Cdp.NoUsdcCustody.selector, pid));
        cdp.extractFrozenCollateral(pid, BUYER, 0, ALICE);

        // Bad-debt routing no longer demands a clone, so it fails on the
        // predicate that actually matters — the position is not frozen.
        vm.prank(AUCTION);
        vm.expectRevert(abi.encodeWithSelector(Cdp.PositionNotFrozen.selector, pid));
        cdp.routeFrozenToBadDebt(pid);
    }

    /// @notice `closePosition` must pay an ISOLATED position out of its own
    ///         custody clone, never out of the shared pool.
    /// @dev    N1 instance regression. `withdraw` STEP 3 has always branched on
    ///         `isCustodiedDenom` (Cdp.sol, the `pushOut` leg); `closePosition`
    ///         STEP 6 did not, and sent unconditionally from the pooled balance.
    ///         Nothing caught it because custody previously required the explicit
    ///         `ensureUsdcCustody` opt-in, so no test ever closed an isolated
    ///         position. CUSTODY_VALUE_FLOOR makes promotion AUTOMATIC at $5,
    ///         which turns that latent hole into the default path — so the fix
    ///         ships with the floor rather than after it.
    ///
    ///         The fixture is built so the BUGGY path SUCCEEDS BY STEALING
    ///         rather than merely reverting: the pooled victim's sub-floor dust is the only
    ///         USDC in the pool, and Alice's close is sized to fit inside it. A
    ///         pool-sourced payout therefore hands Alice the pooled victim's money and the
    ///         pool-balance assertion below is what fails. Pinning the victim's
    ///         balance — not just "Alice got paid" — is the whole point.
    function test_Custody_ClosePosition_PaysFromCloneNotSharedPool() public {
        // BOB: sub-floor dust, stays POOLED. This is the money at risk.
        vm.startPrank(BOB);
        usdc.approve(address(cdp), type(uint256).max);
        uint256 pidVictim = cdp.deposit(0, BOB, _funds(USDC, 4e18));
        vm.stopPrank();
        assertEq(cdp.usdcCustodyOf(pidVictim), address(0), "the pooled victim stays pooled below floor");
        assertEq(usdc.balanceOf(address(cdp)), 4e18, "the pooled victim's dust is the pool's only USDC");

        // Alice: above the floor, so she is ISOLATED into her own clone.
        vm.startPrank(ALICE);
        usdc.approve(address(cdp), type(uint256).max);
        uint256 pidAlice = cdp.deposit(0, ALICE, _funds(USDC, 3e18));
        cdp.deposit(pidAlice, ALICE, _funds(USDC, 3e18)); // crosses $5 -> promote
        vm.stopPrank();
        address cloneAlice = cdp.usdcCustodyOf(pidAlice);
        assertTrue(cloneAlice != address(0), "Alice promoted above the floor");
        assertEq(usdc.balanceOf(cloneAlice), 6e18, "Alice's USDC migrated into her clone");
        assertEq(usdc.balanceOf(address(cdp)), 4e18, "pool still holds ONLY the pooled victim's dust");

        uint256 aliceBefore = usdc.balanceOf(ALICE);

        // Zero-debt close: STEP 2 is a no-op, so this exercises STEP 6's payout
        // routing in isolation with no CDT plumbing.
        vm.prank(ALICE);
        cdp.closePosition(pidAlice, 1e18, USDC); // 100%

        assertEq(usdc.balanceOf(ALICE) - aliceBefore, 6e18, "Alice paid her full collateral");
        // THE ASSERTION THAT FAILS ON THE BUG: a pool-sourced payout would have
        // drained the pooled victim to cover Alice.
        assertEq(usdc.balanceOf(address(cdp)), 4e18, "the pooled victim's pooled dust untouched by Alice's close");
        assertEq(usdc.balanceOf(cloneAlice), 0, "Alice's clone drained by the close");
    }

    function _openCustodyAmount(uint256 amount) internal returns (uint256 pid) {
        vm.startPrank(ALICE);
        usdc.approve(address(cdp), type(uint256).max);
        pid = cdp.deposit(0, ALICE, _funds(USDC, amount));
        vm.stopPrank();
    }

    function test_Custody_PooledFeeActuallyTransfers() public {
        uint256 pid = _openCustodyAmount(4e18);
        vm.prank(ENGINE);
        bool skipped = cdp.pullFee(pid, ALICE, USDC, 1e18, BUYER);
        assertFalse(skipped);
        assertEq(usdc.balanceOf(BUYER), 1e18, "successful fee must physically transfer");
        assertEq(usdc.balanceOf(address(cdp)), 3e18);
    }

    function test_Custody_PooledSellWallActuallyTransfers() public {
        uint256 pid = _openCustodyAmount(4e18);
        CFR_SellWall wall = new CFR_SellWall();
        vm.prank(OWNER);
        cdp.setSellWallRouter(address(wall));
        bytes32[] memory denoms = new bytes32[](1);
        denoms[0] = USDC;
        uint256[] memory amounts = new uint256[](1);
        amounts[0] = 1e18;
        vm.prank(ENGINE);
        (, bool[] memory skipped) = cdp.sellCollateralViaWall(pid, ALICE, denoms, amounts, 0);
        assertFalse(skipped[0]);
        assertEq(usdc.balanceOf(address(wall)), 1e18, "unskipped sale must physically transfer");
        assertEq(wall.sold(), 1e18);
    }

    // Class detector: every successful engine extraction must match physical
    // custody deltas, independently of the holder tier and extraction route.
    function testFuzz_Custody_ExtractionConservesTokens(uint96 rawAmount, bool isolated, bool wallRoute) public {
        uint256 depositAmount = isolated ? 10e18 : 4e18;
        uint256 amount = bound(uint256(rawAmount), 1, depositAmount);
        uint256 pid = _openCustodyAmount(depositAmount);
        address holder = isolated ? cdp.custodyOf(pid) : address(cdp);
        address recipient = BUYER;
        bool skipped;
        if (wallRoute) {
            CFR_SellWall wall = new CFR_SellWall();
            recipient = address(wall);
            vm.prank(OWNER);
            cdp.setSellWallRouter(recipient);
            bytes32[] memory denoms = new bytes32[](1);
            denoms[0] = USDC;
            uint256[] memory amounts = new uint256[](1);
            amounts[0] = amount;
            vm.prank(ENGINE);
            (, bool[] memory flags) = cdp.sellCollateralViaWall(pid, ALICE, denoms, amounts, 0);
            skipped = flags[0];
        } else {
            vm.prank(ENGINE);
            skipped = cdp.pullFee(pid, ALICE, USDC, amount, recipient);
        }
        assertFalse(skipped);
        assertEq(usdc.balanceOf(recipient), amount, "recipient delta");
        assertEq(usdc.balanceOf(holder), depositAmount - amount, "holder delta");
    }

    function test_Custody_EnsureRespectsFloorAndPromotesExistingBalance() public {
        uint256 pid = _openCustodyAmount(4e18);
        assertEq(cdp.ensureUsdcCustody(pid), address(0), "explicit trigger cannot bypass floor");
        oracle.setPrice(USDC, 125e16); // Exactly $5; price drift alone does not promote.
        assertEq(cdp.custodyOf(pid), address(0));
        address clone = cdp.ensureUsdcCustody(pid);
        assertTrue(clone != address(0));
        assertEq(usdc.balanceOf(clone), 4e18);
        assertEq(cdp.ensureUsdcCustody(pid), clone, "idempotent");
    }

    function _assertCustodyUnchangedWithoutPrice(uint256 amount, bytes32 failingDenom, uint8 mode) internal {
        uint256 pid = _openCustodyAmount(amount);
        vm.startPrank(ALICE);
        atomToken.approve(address(cdp), type(uint256).max);
        cdp.deposit(pid, ALICE, _funds(ATOM, 1e18));
        vm.stopPrank();
        address clone = cdp.custodyOf(pid);
        uint256 freeBefore = collateral.custodyFreeListLength();
        uint256 poolBefore = usdc.balanceOf(address(cdp));
        // Set a below-floor quote but make its health/availability unknown.
        // The missing quote can be for either component of the aggregate.
        oracle.setPrice(USDC, 1e15);
        oracle.setFailureMode(failingDenom, mode);
        vm.prank(BOB); // unrelated permissionless caller
        assertEq(cdp.ensureUsdcCustody(pid), clone, "unavailable value must retain clone");
        assertEq(cdp.custodyOf(pid), clone);
        assertEq(usdc.balanceOf(clone), amount, "isolation balance preserved");
        assertEq(usdc.balanceOf(address(cdp)), poolBefore, "no sweep into pool");
        assertEq(collateral.custodyFreeListLength(), freeBefore, "no recycling during outage");

        // Availability restored: the now-known low valuation legitimately demotes.
        oracle.setFailureMode(failingDenom, 0);
        vm.prank(BOB);
        assertEq(cdp.ensureUsdcCustody(pid), address(0));
        assertEq(usdc.balanceOf(clone), 0);
        assertEq(usdc.balanceOf(address(cdp)), poolBefore + amount);
        assertEq(collateral.custodyFreeListLength(), freeBefore + 1);
    }

    function test_Custody_EnsureOracleRevertPreservesIsolation() public {
        _assertCustodyUnchangedWithoutPrice(10e18, USDC, 1);
    }

    // Class detector: custody must not move on unavailable partial valuations,
    // whether the failing component is custodied or pooled and whether the
    // oracle fails by reverting, reporting unsafe, or failing its safety view.
    function testFuzz_Custody_UnavailableValuationCannotChangeIsolation(
        uint96 rawAmount, bool failNonCustodied, uint8 rawMode
    ) public {
        uint256 amount = bound(uint256(rawAmount), 5e18, 100e18);
        uint8 mode = uint8(bound(uint256(rawMode), 1, 3));
        _assertCustodyUnchangedWithoutPrice(amount, failNonCustodied ? ATOM : USDC, mode);
    }
}
