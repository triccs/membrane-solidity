// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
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
        // No custody registration: CUSTODY IS DEFAULT-ON (owner ruling
        // 2026-09-18). Both ATOM and USDC have their ERC20 wired above, so
        // `isCustodiedDenom` is true for both with no owner call.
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

    // ============================================================
    // Free-list scan bound (2026-09-19) — the promote-path DoS
    // ============================================================
    //
    // `acquireClone` used to scan the WHOLE free-list. Every candidate costs
    // three external staticcalls (`detached()`, `cdp()`, `isEmpty()`) and
    // `isEmpty()` itself walks the candidate's `_tokens` list, so a long enough
    // prefix of never-acceptable entries runs the caller out of gas. The revert
    // rolls the `pop()`s back, which makes the prefix PERMANENT and bricks every
    // promote — i.e. every deposit into a position above `CUSTODY_VALUE_FLOOR`.
    //
    // NOT INHERITED — it belongs to the 2026-09-18 default-on custody change.
    // Before default-on nothing was custodied, so no clone was ever minted or
    // released and `_custodyFreeList` was provably always empty. Default-on is
    // what makes released clones ordinary, and therefore what makes a poisoned
    // free-list reachable at all.

    /// @dev Mirrors `Collateral.MAX_FREE_LIST_SCAN`, which is `internal` with no
    ///      view. Hard-coded on purpose: these tests are what pins the bound, so
    ///      changing it in the contract must be a deliberate edit here too.
    uint256 internal constant SCAN_CAP = 5;

    /// @dev EXPLICIT ceiling on a single `acquireClone`, applied at the call
    ///      site. `foundry.toml` sets `block_gas_limit` to 1e13, which turns an
    ///      unbounded loop into a multi-GB OOM rather than a failure, so a test
    ///      that inherits the block budget cannot fail for the reason it claims.
    ///      Sizing: a candidate costs ~19k gas (cold element SLOAD, the `pop()`
    ///      SSTORE, cold account access, two cold SLOADs in `detached()`/`cdp()`,
    ///      and `isEmpty()`'s cold `balanceOf`). The BOUNDED path is therefore
    ///      ~5 * 19k plus a fresh `Clones.clone` + `initialize` (~85k) — call it
    ///      ~190k, so 400k leaves roughly 2x headroom. The UNBOUNDED path over
    ///      the 45-entry list below is ~870k, comfortably past the ceiling even
    ///      if the per-candidate estimate is half of what it should be. Keep any
    ///      future adjustment BETWEEN those two numbers; raising it above the
    ///      unbounded cost would silently retire the regression.
    uint256 internal constant ACQUIRE_GAS_BUDGET = 400_000;

    /// @dev Local mirror of `Collateral.CustodyCloneAcquired` so `expectEmit` can
    ///      match on the recycled-vs-minted flag. `expectEmit` compares topics
    ///      and data, never the declaring type.
    event CustodyCloneAcquired(uint256 indexed positionId, address indexed clone, bool recycled);

    /// @dev Mint `n` DISTINCT clones and release every one onto the free-list,
    ///      returned in push order (index 0 is the BOTTOM; `acquireClone` pops
    ///      from the tail). The positions must be live SIMULTANEOUSLY or each
    ///      promote would recycle the previous clone instead of minting a fresh
    ///      one — hence synthetic owners, since `MAX_POSITIONS_AMOUNT` caps
    ///      concurrent positions at 9 per OWNER. ALICE funds them all; `deposit`
    ///      pulls from `msg.sender` and credits `positionOwner`.
    function _releaseDistinctClones(uint256 n) internal returns (address[] memory clones) {
        clones = new address[](n);
        uint256[] memory pids = new uint256[](n);
        address[] memory owners = new address[](n);
        vm.prank(ALICE);
        usdc.approve(address(cdp), type(uint256).max);
        for (uint256 i = 0; i < n; ++i) {
            owners[i] = address(uint160(0xC0DE0000 + (i / 9)));
            vm.prank(ALICE);
            pids[i] = cdp.deposit(0, owners[i], _funds(USDC, 10e18));
            clones[i] = cdp.custodyOf(pids[i]);
            assertTrue(clones[i] != address(0), "helper: position promoted");
        }
        for (uint256 i = 0; i < n; ++i) {
            vm.prank(owners[i]);
            cdp.withdraw(pids[i], _funds(USDC, 10e18)); // fully out -> demote + release
        }
        assertEq(collateral.custodyFreeListLength(), n, "helper: every clone released");
    }

    /// @dev 1 wei of USDC donated to a RELEASED clone makes `isEmpty()` false
    ///      forever: `_tokens` is never pruned, `isEmpty()` reads live
    ///      `balanceOf`, and only the CDP can move a clone's funds — and it
    ///      never will, because the clone is bound to no position.
    function _poison(address clone) internal {
        vm.prank(ALICE);
        usdc.transfer(clone, 1);
    }

    /// @notice THE DoS IS CLOSED: a free-list whose whole visible head is
    ///         poisoned still yields a working clone, inside a bounded gas
    ///         budget, and the position that asked for it gets a FRESHLY MINTED
    ///         one rather than any of the poisoned entries.
    /// @dev    TWO-SIDED INVARIANT. The number is "candidates inspected per
    ///         `acquireClone`". THE ATTACKER WANTS IT UP — every extra candidate
    ///         adds ~19k gas to every promote in the system, and unbounded it
    ///         reaches the block limit and bricks the capital path permanently.
    ///         WHAT IT COSTS HIM: one full promote/demote cycle per entry (an
    ///         above-floor deposit plus a full withdraw, at real gas) and 1 wei
    ///         donated per clone. THE PROTOCOL WANTS IT BOUNDED, not zero —
    ///         zero would stop recycling and let the un-reclaimable (EIP-6780)
    ///         clone population ratchet with CUMULATIVE positions; that side is
    ///         pinned by `test_Custody_ScanCap_StillRecyclesHeadClone`.
    function test_Custody_FreeListScanIsBounded_PoisonedHeadCannotBrickPromote() public {
        address[] memory poisoned = _releaseDistinctClones(45);
        for (uint256 i = 0; i < poisoned.length; ++i) _poison(poisoned[i]);

        // Pre-fix, ALL 45 are walked in one call. Post-fix, exactly SCAN_CAP.
        uint256 lenBefore = collateral.custodyFreeListLength();
        vm.prank(address(cdp));
        uint256 gasBefore = gasleft();
        address got = collateral.acquireClone{gas: ACQUIRE_GAS_BUDGET}(12345);
        uint256 gasUsed = gasBefore - gasleft();

        // DOES NOT REVERT and DOES NOT RUN OUT OF GAS: reaching this line at all
        // is the first half of the claim, the budget is the second.
        assertTrue(got != address(0), "acquire returned a clone");
        assertLt(gasUsed, ACQUIRE_GAS_BUDGET, "bounded scan fits the explicit budget");
        // The bound itself, independent of any gas estimate.
        assertEq(lenBefore - collateral.custodyFreeListLength(), SCAN_CAP, "exactly MAX_FREE_LIST_SCAN inspected");

        // FRESHLY MINTED, and working: a poisoned entry holds 1 wei, this holds
        // nothing, is attached, and is bound to this CDP.
        assertEq(usdc.balanceOf(got), 0, "fresh clone holds nothing");
        assertTrue(PositionCustody(got).isEmpty(), "fresh clone is empty");
        assertFalse(PositionCustody(got).detached(), "fresh clone is attached");
        assertEq(PositionCustody(got).cdp(), address(cdp), "fresh clone is bound to this CDP");

        // The REAL caller path, not just the pranked one: an ordinary
        // above-floor deposit still promotes with 40 poisoned entries left.
        vm.startPrank(BOB);
        usdc.approve(address(cdp), type(uint256).max);
        uint256 pid = cdp.deposit(0, BOB, _funds(USDC, 10e18));
        vm.stopPrank();
        address bobClone = cdp.custodyOf(pid);
        assertTrue(bobClone != address(0), "promote still works against a poisoned free-list");
        assertEq(usdc.balanceOf(bobClone), 10e18, "BOB's collateral isolated in his own clone");
        assertEq(collateral.custodyFreeListLength(), 35, "the deposit drained SCAN_CAP more entries");
    }

    /// @notice SELF-DRAINING: the bounded scan still POPS what it inspects, so a
    ///         poisoned prefix is consumed SCAN_CAP entries per acquisition and a
    ///         genuinely recyclable clone underneath it is eventually reached.
    /// @dev    TWO-SIDED INVARIANT. The number is the free-list length. THE
    ///         ATTACKER WANTS IT FLAT — a prefix that survives every acquisition
    ///         taxes every future promote forever. THE PROTOCOL WANTS IT STRICTLY
    ///         FALLING, which is what makes the attack a rent rather than a
    ///         brick. WHAT IT COSTS HIM: SCAN_CAP promote/demote cycles + 5 wei
    ///         to tax ONE victim promote by ~95k gas, and he pays that again for
    ///         the next one. The ratio is the point — the defender pays gas, the
    ///         attacker pays gas AND capital AND does it 5x per victim call.
    function test_Custody_PoisonedPrefixSelfDrains_DeepCloneEventuallyReached() public {
        address[] memory all = _releaseDistinctClones(13);
        address deepClean = all[0]; // BOTTOM of the LIFO: untouched, recyclable.
        for (uint256 i = 1; i < all.length; ++i) _poison(all[i]);

        // 12 poisoned above 1 clean == 3 acquisitions to reach the clean one.
        vm.prank(address(cdp));
        address fresh1 = collateral.acquireClone{gas: ACQUIRE_GAS_BUDGET}(1);
        assertEq(collateral.custodyFreeListLength(), 8, "first acquire drained SCAN_CAP");
        vm.prank(address(cdp));
        address fresh2 = collateral.acquireClone{gas: ACQUIRE_GAS_BUDGET}(2);
        assertEq(collateral.custodyFreeListLength(), 3, "second acquire drained SCAN_CAP more");
        assertTrue(fresh1 != deepClean && fresh2 != deepClean, "clean clone not reached yet");

        // Third call pops the last 3 poisoned entries and lands on the clean one
        // within the same budget - the prefix drained itself.
        vm.prank(address(cdp));
        address recycled = collateral.acquireClone{gas: ACQUIRE_GAS_BUDGET}(3);
        assertEq(recycled, deepClean, "deep recyclable clone reached once the prefix drained");
        assertEq(collateral.custodyFreeListLength(), 0, "free-list fully consumed");
    }

    /// @notice THE CAP DID NOT BREAK RECYCLING: an ordinary released, empty clone
    ///         at the head of the list is still REUSED, not freshly minted.
    /// @dev    The other side of the bound. `CustodyCloneAcquired`'s `recycled`
    ///         flag is the discriminator, so this fails if a future "fix" ever
    ///         reaches the fresh-mint fallthrough while a valid candidate sits on
    ///         the list. TWO-SIDED INVARIANT: the number is clones in existence.
    ///         NOBODY wants it up — EIP-6780 means a clone can never be
    ///         reclaimed, so a broken recycler makes the population ratchet with
    ///         cumulative rather than concurrent positions, an unbounded state
    ///         cost the PROTOCOL pays and no attacker has to fund.
    function test_Custody_ScanCap_StillRecyclesHeadClone() public {
        address[] memory one = _releaseDistinctClones(1);

        // Search the logs rather than using `expectEmit`: the deposit pulls USDC
        // first, so `Approval`/`Transfer` land before `CustodyCloneAcquired` and
        // an order-sensitive matcher fails on an unrelated event. What is being
        // pinned is that the clone was RECYCLED (recycled == true), not where in
        // the log stream that fact appears.
        vm.recordLogs();
        vm.startPrank(BOB);
        usdc.approve(address(cdp), type(uint256).max);
        uint256 pid = cdp.deposit(0, BOB, _funds(USDC, 10e18));
        vm.stopPrank();

        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes32 sig = keccak256("CustodyCloneAcquired(uint256,address,bool)");
        bool sawRecycle;
        for (uint256 i = 0; i < logs.length; ++i) {
            if (logs[i].emitter != address(collateral) || logs[i].topics[0] != sig) continue;
            assertEq(address(uint160(uint256(logs[i].topics[2]))), one[0], "event names the head clone");
            assertTrue(abi.decode(logs[i].data, (bool)), "event says RECYCLED, not freshly minted");
            sawRecycle = true;
        }
        assertTrue(sawRecycle, "CustodyCloneAcquired was emitted by Collateral");

        assertEq(cdp.custodyOf(pid), one[0], "head clone recycled, not freshly minted");
        assertEq(collateral.custodyFreeListLength(), 0, "recycle consumed the entry");
        assertEq(usdc.balanceOf(one[0]), 10e18, "recycled clone holds the new position's funds");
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
