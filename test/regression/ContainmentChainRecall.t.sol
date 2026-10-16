// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {RealWiringFixture} from "../RealWiringFixture.sol";
import {CS3MockTransmuter} from "../CS3Fixture.sol";
import {MockExternalVenue} from "../DeploymentVault/MockExternalVenue.sol";

import {Cdp} from "../../contracts/Cdp.sol";
import {LiquidationEngine} from "../../contracts/LiquidationEngine.sol";
import {CuratorRegistry} from "../../contracts/CuratorRegistry.sol";
import {CuratorAllocator} from "../../contracts/CuratorAllocator.sol";
import {CuratorVaultFactory} from "../../contracts/CuratorVaultFactory.sol";
import {CuratorVault} from "../../contracts/vaults/CuratorVault.sol";
import {CuratorBondEscrow} from "../../contracts/vaults/CuratorBondEscrow.sol";
import {DeploymentVault4626} from "../../contracts/vaults/DeploymentVault4626.sol";
import {DeploymentVaultFactory} from "../../contracts/vaults/DeploymentVaultFactory.sol";
import {deployCuratorVaultFactory} from "../mocks/MockDeploymentVaultProvenance.sol";

/// @notice CS-3 CONTAINMENT, end to end, under the OWNER RULING of 2026-09-07:
///         "we are containing DVs in CVs so we don't need the LE to be able to
///         see them any more."
///
///         The shape the ruling asserts:
///
///             borrower ──deposit──► CuratorVault ──supplyQueue──► DeploymentVault ──► external 4626
///                │                       ▲
///                └──allocator auto-bind─┘              (ONLY a CuratorVault)
///
///             LiquidationEngine ──recall──► CuratorVault ──_pullForWithdraw──► DeploymentVault
///
///         Two properties, and the test fails if either breaks:
///
///           (a) CONTAINMENT — configured Cdp instances reject borrower-driven
///               registration. The CuratorAllocator atomically binds only the
///               listed CuratorVault receiving measured principal, so a bare
///               DeploymentVault cannot consume a recall-pointer slot.
///
///           (b) REACHABILITY — the capital the borrower parked BEHIND that
///               DeploymentVault is still recalled at liquidation, through the
///               CuratorVault acting as an ordinary ERC-4626 LP. Asserted as a
///               real value delta out of the DeploymentVault's own position and
///               a real drop in the position's debt, driven by the REAL
///               `LiquidationEngine`.
///
///         (b) is the property the hard gate depends on. If the CV→DV leg ever
///             stops recalling, containment stops being contained and borrower
///             capital becomes unreachable — the same failure the abandoned
///             soft-gate design was trying to avoid, one layer up.
///
/// @dev    REAL: `Cdp`, `LiquidationEngine`, `CuratorRegistry`,
///         `CuratorVaultFactory`, `CuratorVault`, `DeploymentVaultFactory`,
///         `DeploymentVault4626`. DOUBLES: `MockExternalVenue` (the genuinely
///         external ERC-4626 the DV deploys into) and `CS3MockTransmuter` (the
///         CV's `drawTracker`; its public conversion keeps a known usage fee,
///         while authenticated liquidation recall is fee-free.

contract GasTailVenue {
    IERC20 public immutable underlying;
    mapping(address => uint256) public balanceOf;
    uint256 public totalShares;
    uint256 public withdrawGasFloor;
    bool public consumeAllGasOnWithdraw;

    constructor(IERC20 underlying_) {
        underlying = underlying_;
    }

    function asset() external view returns (address) {
        return address(underlying);
    }

    function setWithdrawGasFloor(uint256 floor) external {
        withdrawGasFloor = floor;
    }

    function setConsumeAllGasOnWithdraw(bool enabled) external {
        consumeAllGasOnWithdraw = enabled;
    }

    function maxDeposit(address) external pure returns (uint256) {
        return type(uint256).max;
    }

    function maxWithdraw(address owner) external view returns (uint256) {
        uint256 bal = underlying.balanceOf(address(this));
        return balanceOf[owner] < bal ? balanceOf[owner] : bal;
    }

    function previewRedeem(uint256 shares) external pure returns (uint256) {
        return shares;
    }

    function deposit(uint256 assets, address receiver) external returns (uint256 shares) {
        underlying.transferFrom(msg.sender, address(this), assets);
        balanceOf[receiver] += assets;
        totalShares += assets;
        return assets;
    }

    function withdraw(uint256 assets, address receiver, address owner) external returns (uint256 shares) {
        require(balanceOf[owner] >= assets, "shares");
        if (consumeAllGasOnWithdraw) {
            assembly ("memory-safe") {
                for {} 1 {} {}
            }
        }
        uint256 x;
        uint256 floor = withdrawGasFloor;
        while (floor != 0 && gasleft() > floor) x = uint256(keccak256(abi.encode(x)));
        balanceOf[owner] -= assets;
        totalShares -= assets;
        underlying.transfer(receiver, assets);
        return assets;
    }

    function redeem(uint256 shares, address receiver, address owner) external returns (uint256 assets) {
        require(balanceOf[owner] >= shares, "shares");
        balanceOf[owner] -= shares;
        totalShares -= shares;
        underlying.transfer(receiver, shares);
        return shares;
    }
}

contract ContainmentChainRecallTest is RealWiringFixture {
    DeploymentVaultFactory internal dvFactory;
    DeploymentVault4626 internal dvImpl;
    DeploymentVault4626 internal dvPaired; // the CONTAINED DeploymentVault
    GasTailVenue internal extVenue;
    CuratorVaultFactory internal cvFactory;
    CuratorRegistry internal registry;
    CuratorAllocator internal curatorAllocator;
    CuratorVault internal cv; // the ONLY registrable venue
    CS3MockTransmuter internal tm;

    bytes32 internal constant IMPL_ID = bytes32("erc4626");
    address internal constant SELL_WALL = address(0x50AA);
    address internal constant REVDIST_SINK = address(0xDDDD);
    address internal constant KEEPER = address(0x4EEE);
    address internal constant CURATOR = address(0xC0FFEE);
    address internal constant ALLOC = address(0xA110C);

    uint256 internal constant FEE_WAD = 1e16; // 1% Transmuter usage fee
    uint256 internal constant CV_TIMELOCK = 1 days; // CuratorVault MIN_TIMELOCK
    uint256 internal constant DV_SEED = 10_000e18;
    uint256 internal constant STAKE = 50_000e18; // ALICE's capital in the CV
    /// @dev A direct-to-DeploymentVault position remains possible outside the
    ///      carry path. It cannot self-register for coverage once allocator
    ///      auto-binding is wired.
    uint256 internal constant DIRECT_DV_STAKE = 1000e18;
    uint256 internal constant COLLAT = 100e18; // WETH @ $2000 = $200k
    uint256 internal constant BORROW = 20_000e18;

    function servedAsset() external view returns (address) {
        return address(usdc);
    }

    function _makePositionLiquidatable() internal {
        // 100 WETH now values at 10k against a 20k debt, so Cdp's own
        // solvency and price-safety gates authorize the engine call.
        oracle.setPrice(WETH, 100e18);
    }

    function setUp() public virtual override {
        super.setUp();

        // `RealWiringFixture` constructs the engine but never initializes it,
        // so `positionView`/`cdtToken` are unset and Steps 1 and 1.5 no-op.
        // Point the REAL engine at the REAL Cdp.
        vm.startPrank(OWNER);
        engine.initialize(
            address(0), // badDebtSink
            address(0), // debtAuction
            address(0), // feeExtractor
            address(0), // liqQueue
            address(cdp), // positionView — the REAL Cdp
            address(0), // protocolFeeRecipient
            address(0) // transmuterAssign
        );
        engine.setCdtToken(IERC20(address(cdt)));
        vm.stopPrank();

        tm = new CS3MockTransmuter(IERC20(address(usdc)), IERC20(address(cdt)), FEE_WAD);
        extVenue = new GasTailVenue(IERC20(address(usdc)));
        dvImpl = new DeploymentVault4626();
        registry = new CuratorRegistry(OWNER, GOV, IERC20(address(cdt)));
        curatorAllocator = new CuratorAllocator(registry, address(cdt), address(usdc));

        // `liquidationEngine_` MUST be the real engine: it becomes each vault's
        // immutable `onlyLiquidationEngine` principal.
        dvFactory = new DeploymentVaultFactory(
            OWNER, GOV, address(cdt), address(usdc), address(tm), address(engine), address(cdp), SELL_WALL
        );
        cvFactory = deployCuratorVaultFactory(address(dvFactory));

        vm.startPrank(OWNER);
        registry.initialize(REVDIST_SINK, address(cvFactory), address(this), address(curatorAllocator));
        registry.setTransmuter(address(tm));
        dvFactory.registerImplementation(IMPL_ID, address(dvImpl));
        cdt.mint(address(tm), 100_000_000e18); // Transmuter CDT inventory
        usdc.mint(KEEPER, DV_SEED);
        usdc.mint(ALICE, STAKE);
        cdp.setCuratorAllocator(address(curatorAllocator));
        curatorAllocator.setCdp(address(cdp));
        vm.stopPrank();

        // ---- the CONTAINED DeploymentVault (usdc-denominated, matching the CV)
        vm.startPrank(KEEPER);
        usdc.approve(address(dvFactory), type(uint256).max);
        dvPaired = DeploymentVault4626(
            dvFactory.createVault(IMPL_ID, address(usdc), "dvUSD", "dvUSD", abi.encode(address(extVenue)), DV_SEED)
        );
        vm.stopPrank();

        // ---- the CuratorVault: the ONLY coverage-eligible venue (C2).
        CuratorVault.CoreParams memory p = CuratorVault.CoreParams({
            owner: OWNER,
            asset: address(usdc), // asset() != cdt ⇒ redemptionExposed (HP-35)
            name: "cv",
            symbol: "cv",
            cdt: address(cdt),
            registry: address(registry),
            drawTracker: address(tm),
            revenueDistributor: REVDIST_SINK,
            timelock: CV_TIMELOCK,
            bufferTargetWad: 0
        });
        cv = CuratorVault(payable(cvFactory.createCuratorVault(p, bytes32("chain"))));

        vm.startPrank(OWNER);
        // ONE wire (owner ruling 2026-09-07): `onlyLiquidationEngine` derives
        // live from `Cdp.liquidationEngine()`, so there is no engine address to
        // supply and no ordering to get wrong.
        cv.setCdpContract(address(cdp));
        cv.setCurator(CURATOR);
        cv.setIsAllocator(ALLOC, true);
        vm.stopPrank();
        vm.prank(CURATOR);
        cv.acceptCurator();

        // ---- wire the DV in as the CV's single venue. `_setCap` appends to
        //      `withdrawQueue`, so one call arms both the recall and the
        //      valuation walk.
        vm.prank(CURATOR);
        cv.submitCap(address(dvPaired), 1_000_000e18); // a raise ⇒ timelocked
        skip(CV_TIMELOCK);
        cv.acceptCap(address(dvPaired)); // permissionless apply
        address[] memory q = new address[](1);
        q[0] = address(dvPaired);
        vm.prank(ALLOC);
        cv.setSupplyQueue(q);

        vm.prank(OWNER);
        cv.renounceOwnership();
        registry.list(address(cv));

        assertTrue(registry.isListed(address(cv)), "fixture: CuratorVault provenance/listing missing");
        assertFalse(registry.isListed(address(dvPaired)), "fixture: bare DeploymentVault was listed");
        assertEq(cv.liquidationEngine(), address(engine), "fixture: LE derived from the Cdp");
    }

    function test_containedDeploymentVault_isUnregistrable_butStillRecalledThroughTheCuratorVault() public {
        uint256 pid = _openBorrow(ALICE, COLLAT, BORROW);
        // ---- the borrower deposits into the CV, which supplies the DV, which
        //      deploys into the external venue. The same allocator transaction
        //      binds the measured principal to the borrower's position.
        _fundRequiredPairedBond(cv, STAKE);
        vm.startPrank(ALICE);
        usdc.approve(address(curatorAllocator), STAKE);
        curatorAllocator.allocate(pid, address(cv), STAKE);
        vm.stopPrank();

        uint256 dvSharesHeldByCv = dvPaired.balanceOf(address(cv));
        assertGt(dvSharesHeldByCv, 0, "the CuratorVault holds a DeploymentVault position");
        assertGt(dvPaired.convertToAssets(dvSharesHeldByCv), 0, "and that position is worth something");
        assertGt(cv.coverageOf(ALICE), 0, "the borrower's coverage sits behind that chain");

        // ================================================================
        // (a) CONTAINMENT — the DeploymentVault is UNREGISTRABLE.
        // ================================================================
        // Give ALICE a real direct DV position as a negative control. Even real
        // funds cannot enter the carry set through the disabled manual API.
        vm.prank(OWNER);
        usdc.mint(ALICE, DIRECT_DV_STAKE);
        vm.startPrank(ALICE);
        usdc.approve(address(dvPaired), DIRECT_DV_STAKE);
        dvPaired.deposit(DIRECT_DV_STAKE, ALICE);
        vm.stopPrank();
        assertGt(dvPaired.retrievableCdt(ALICE), 0, "negative-control DV position has no funds");

        vm.prank(ALICE);
        (bool manualBind,) = address(cdp)
            .call(
                abi.encodeWithSignature(
                    "registerDeploymentVenue(uint256,address,uint256)", pid, address(dvPaired), STAKE
                )
            );
        assertFalse(manualBind, "borrower register selector remains callable");
        assertEq(cdp.deployedToLength(pid), 1, "manual DV call changed the auto-bound pointer");

        // The CuratorVault, and only the CuratorVault, was auto-bound.
        assertEq(cdp.deployedToLength(pid), 1, "the CV is the sole recall pointer");
        Cdp.DeploymentVenue[] memory list = cdp.getDeployedTo(pid);
        assertEq(list[0].venue, address(cv), "and it is the CuratorVault");
        assertEq(cdp.venueCoverageClaimedBy(ALICE, address(cv)), pid, "stamped");
        assertGt(cdp.positionCoverage(pid), 0, "and it actually covers");

        // ================================================================
        // (b) REACHABILITY — the LE recalls Cdp → CV → DV.
        // ================================================================
        (uint256 debtBefore,,) = cdp.positionDebt(pid, ALICE);
        assertGt(debtBefore, 0, "there is debt for a recall to offset");

        // The CV holds no idle: `_deposit` pushed everything down the supply
        // queue. So any CDT the LE receives MUST have come back up through the
        // DeploymentVault.
        assertEq(cv.idleLedger(), 0, "no idle shortcut: the recall must reach the DV");
        uint256 dvSharesBefore = dvPaired.balanceOf(address(cv));
        uint256 extVenueUsdcBefore = usdc.balanceOf(address(extVenue));
        uint256 aliceCvSharesBefore = cv.balanceOf(ALICE);
        uint256 alicePrincipalBefore = cv.depositPrincipal(ALICE);
        uint256 trackedBefore = registry.trackedAum(address(cv));
        uint256 routedBefore = curatorAllocator.principalOf(ALICE, address(cv));

        _makePositionLiquidatable();
        vm.prank(KEEPER);
        uint256 gasBefore = gasleft();
        cdp.liquidate(pid, ALICE);
        emit log_named_uint("cold routed CuratorVault liquidation gas", gasBefore - gasleft());

        // The DeploymentVault's own position shrank — the recall traversed
        // BOTH hops, not just the CuratorVault's surface.
        assertLt(
            dvPaired.balanceOf(address(cv)),
            dvSharesBefore,
            "CHAIN BROKEN: the CuratorVault never pulled from its DeploymentVault"
        );
        assertLt(
            usdc.balanceOf(address(extVenue)),
            extVenueUsdcBefore,
            "CHAIN BROKEN: value never came back out of the external venue"
        );

        // ...and landed as a real debt offset on the position.
        (uint256 debtAfter,,) = cdp.positionDebt(pid, ALICE);
        assertLt(debtAfter, debtBefore, "the recall offset no debt");

        // ...paid for out of the borrower's own CV position, at her cost basis.
        assertLt(cv.balanceOf(ALICE), aliceCvSharesBefore, "the borrower's CV shares were burned");
        assertLt(cv.depositPrincipal(ALICE), alicePrincipalBefore, "and her cost basis reduced");
        assertLt(
            curatorAllocator.principalOf(ALICE, address(cv)), routedBefore, "allocator principal debited on recall"
        );
        assertLt(registry.trackedAum(address(cv)), trackedBefore, "tracked AUM debited on recall");
        assertEq(
            curatorAllocator.shareOf(ALICE, address(cv)),
            cv.balanceOf(ALICE),
            "allocator share book matches the user's live shares"
        );
        assertEq(cdp.globalVenueBannedUntil(address(cv)), 0, "mandatory callback did not ban vault");

        // Containment holds after the recall too: still exactly one pointer,
        // still a CuratorVault.
        assertEq(cdp.deployedToLength(pid), 1, "still one pointer");
        assertEq(cdp.getDeployedTo(pid)[0].venue, address(cv), "still the CuratorVault");
    }

    /// @notice RED gas gate: the nested venue withdraw deliberately returns
    ///         with little gas, exercising the mandatory allocator/registry
    ///         debit against CuratorVault's existing 120k tail reserve.
    function test_routedRecall_tailSurvivesNearLimitVenueWithdraw() public {
        extVenue.setWithdrawGasFloor(180_000);
        test_containedDeploymentVault_isUnregistrable_butStillRecalledThroughTheCuratorVault();
    }

    /// @notice A child venue consumes its full withdrawal stipend. A preloaded
    ///         CDT buffer still produces service, so the reserved tail must
    ///         complete the cold allocator and registry debit atomically.
    function test_routedRecall_bufferCompletesAccountingAfterChildGasFailure() public {
        uint256 pid = _openBorrow(ALICE, COLLAT, BORROW);
        _fundRequiredPairedBond(cv, STAKE);
        vm.startPrank(ALICE);
        usdc.approve(address(curatorAllocator), STAKE);
        curatorAllocator.allocate(pid, address(cv), STAKE);
        vm.stopPrank();

        uint256 buffer = 100e18;
        vm.prank(OWNER);
        cdt.mint(address(this), buffer);
        cdt.approve(address(cv), buffer);
        cv.serveRedemption(buffer, buffer, address(this));
        assertEq(cv.cdtBufferLedger(), buffer, "fixture: CDT buffer loaded");

        extVenue.setConsumeAllGasOnWithdraw(true);
        uint256 sharesBefore = cv.balanceOf(ALICE);
        uint256 principalBefore = curatorAllocator.principalOf(ALICE, address(cv));
        uint256 aumBefore = registry.trackedAum(address(cv));
        (uint256 debtBefore,,) = cdp.positionDebt(pid, ALICE);

        // Put the position just beyond its 80% limit so the 100 CDT buffer
        // recall is sufficient to restore solvency even though the child leaf
        // consumes its withdrawal stipend.
        oracle.setPrice(WETH, 249e18);
        vm.prank(KEEPER);
        uint256 gasBefore = gasleft();
        cdp.liquidate(pid, ALICE);
        emit log_named_uint("buffer-tail liquidation gas", gasBefore - gasleft());

        (uint256 debtAfter,,) = cdp.positionDebt(pid, ALICE);
        assertLt(debtAfter, debtBefore, "buffer service did not offset debt");
        assertLt(cv.balanceOf(ALICE), sharesBefore, "user shares not burned");
        assertLt(curatorAllocator.principalOf(ALICE, address(cv)), principalBefore, "allocator principal not debited");
        assertLt(registry.trackedAum(address(cv)), aumBefore, "registry AUM not debited");
        assertEq(curatorAllocator.shareOf(ALICE, address(cv)), cv.balanceOf(ALICE), "share books diverged");
        assertEq(cdp.globalVenueBannedUntil(address(cv)), 0, "vault was banned");
    }

    /// @notice The engine is a synchronous executor behind Cdp's borrower
    ///         eligibility gates. An unrelated caller cannot invoke Step 1.5
    ///         directly and recall capital from a solvent borrower.
    function test_directEngineCallerCannotRecallSolventBorrower() public {
        uint256 pid = _openBorrow(ALICE, COLLAT, BORROW);
        _fundRequiredPairedBond(cv, STAKE);
        vm.startPrank(ALICE);
        usdc.approve(address(curatorAllocator), STAKE);
        curatorAllocator.allocate(pid, address(cv), STAKE);
        vm.stopPrank();

        (uint256 debtBefore,,) = cdp.positionDebt(pid, ALICE);
        uint256 sharesBefore = cv.balanceOf(ALICE);
        uint256 principalBefore = cv.depositPrincipal(ALICE);
        uint256 cdtSupplyBefore = cdt.totalSupply();

        vm.prank(KEEPER);
        vm.expectRevert(abi.encodeWithSelector(LiquidationEngine.NotPositionController.selector, KEEPER, address(cdp)));
        engine.liquidate(pid, ALICE);

        (uint256 debtAfter,,) = cdp.positionDebt(pid, ALICE);
        assertEq(debtAfter, debtBefore, "solvent debt changed");
        assertEq(cv.balanceOf(ALICE), sharesBefore, "solvent shares burned");
        assertEq(cv.depositPrincipal(ALICE), principalBefore, "solvent principal changed");
        assertEq(cdt.totalSupply(), cdtSupplyBefore, "CDT supply changed");
    }

    /// @notice A venue ban is an operational recall tripwire only. Measured
    ///         principal remains carry coverage and bound to its live pointer;
    ///         the engine skips it during the ban and retries it after expiry.
    function test_globalVenueBanRetainsCoverageAndRetriesRecallAfterExpiry() public {
        uint256 alicePid = _openBorrow(ALICE, COLLAT, BORROW);
        uint256 bobPid = _openBorrow(BOB, COLLAT, BORROW);
        _fundRequiredPairedBond(cv, STAKE);
        vm.startPrank(ALICE);
        usdc.approve(address(curatorAllocator), STAKE);
        curatorAllocator.allocate(alicePid, address(cv), STAKE);
        vm.stopPrank();
        vm.prank(OWNER);
        usdc.mint(BOB, STAKE);
        _fundRequiredPairedBond(cv, STAKE);
        vm.startPrank(BOB);
        usdc.approve(address(curatorAllocator), STAKE);
        curatorAllocator.allocate(bobPid, address(cv), STAKE);
        vm.stopPrank();
        assertEq(cdp.positionCoverage(bobPid), STAKE, "fixture: Bob is covered");

        vm.prank(address(engine));
        cdp.markVenueLiquidationFailed(alicePid, address(cv));

        assertGt(cdp.globalVenueBannedUntil(address(cv)), block.timestamp, "ban not active");
        assertEq(cdp.deployedToLength(alicePid), 1, "Alice's pointer was removed");
        assertEq(cdp.deployedToLength(bobPid), 1, "Bob's pointer was removed");
        assertEq(cdp.venueCoverageClaimedBy(ALICE, address(cv)), alicePid, "Alice stamp cleared");
        assertEq(cdp.venueCoverageClaimedBy(BOB, address(cv)), bobPid, "Bob stamp cleared");
        assertEq(cdp.positionCoverage(alicePid), STAKE, "Alice lost carry coverage during ban");
        assertEq(cdp.positionCoverage(bobPid), STAKE, "Bob lost carry coverage during ban");

        // A liquidation while the operational ban is live must not touch the
        // borrower's CuratorVault principal. The engine reads the retained
        // pointer, sees the global ban, and skips the recall.
        uint256 alicePrincipalBefore = curatorAllocator.principalOf(ALICE, address(cv));
        _makePositionLiquidatable();
        _mockFullLiquidationResult(alicePid, ALICE);
        vm.prank(KEEPER);
        cdp.liquidate(alicePid, ALICE);
        assertEq(
            curatorAllocator.principalOf(ALICE, address(cv)), alicePrincipalBefore, "active ban did not skip recall"
        );
        vm.clearMockedCalls();

        // The same venue remains reachable for another bound position once
        // the ban expires; no registration or stamp repair is required.
        skip(cdp.VENUE_BAN_DURATION() + 1);
        uint256 bobPrincipalBefore = curatorAllocator.principalOf(BOB, address(cv));
        (uint256 bobDebtBefore,,) = cdp.positionDebt(bobPid, BOB);
        vm.prank(KEEPER);
        cdp.liquidate(bobPid, BOB);
        (uint256 bobDebtAfter,,) = cdp.positionDebt(bobPid, BOB);
        assertLt(curatorAllocator.principalOf(BOB, address(cv)), bobPrincipalBefore, "expired ban did not retry recall");
        assertLt(bobDebtAfter, bobDebtBefore, "retried recall did not retire debt");
    }

    /// @notice Debt retirement and the matching CDT burn are one transaction.
    ///         Revoking the Cdp's burner role must roll back the venue exit,
    ///         token movement, borrower-share burn and every debt ledger write.
    function test_recallBurnFailureRollsBackDebtAndBorrowerCapital() public {
        uint256 pid = _openBorrow(ALICE, COLLAT, BORROW);
        _fundRequiredPairedBond(cv, STAKE);
        vm.startPrank(ALICE);
        usdc.approve(address(curatorAllocator), STAKE);
        curatorAllocator.allocate(pid, address(cv), STAKE);
        vm.stopPrank();
        _makePositionLiquidatable();

        (uint256 debtBefore,,) = cdp.positionDebt(pid, ALICE);
        uint256 sharesBefore = cv.balanceOf(ALICE);
        uint256 principalBefore = cv.depositPrincipal(ALICE);
        uint256 dvSharesBefore = dvPaired.balanceOf(address(cv));
        uint256 engineCdtBefore = cdt.balanceOf(address(engine));
        uint256 cdpCdtBefore = cdt.balanceOf(address(cdp));
        uint256 supplyBefore = cdt.totalSupply();

        bytes32 burnerRole = cdt.BURNER_ROLE();
        vm.prank(OWNER);
        cdt.revokeRole(burnerRole, address(cdp));

        vm.prank(KEEPER);
        vm.expectRevert();
        cdp.liquidate(pid, ALICE);

        (uint256 debtAfter,,) = cdp.positionDebt(pid, ALICE);
        assertEq(debtAfter, debtBefore, "debt retired without burn");
        assertEq(cv.balanceOf(ALICE), sharesBefore, "borrower shares changed");
        assertEq(cv.depositPrincipal(ALICE), principalBefore, "borrower principal changed");
        assertEq(dvPaired.balanceOf(address(cv)), dvSharesBefore, "nested venue exit persisted");
        assertEq(cdt.balanceOf(address(engine)), engineCdtBefore, "engine kept recalled CDT");
        assertEq(cdt.balanceOf(address(cdp)), cdpCdtBefore, "Cdp kept recalled CDT");
        assertEq(cdt.totalSupply(), supplyBefore, "failed burn changed supply");
    }

    /// @notice The maximum supported CuratorVault fanout must fit the engine's
    ///         mutating-call envelope. All ten leaves hold real capital; a
    ///         Cdp-authorized recall must deliver CDT without globally banning
    ///         the healthy CuratorVault.
    function test_tenLeafRecallFitsMeasuredEnvelopeAndDoesNotBanVault() public {
        uint256 perLeaf = STAKE / 10;
        address[] memory queue = new address[](10);
        queue[0] = address(dvPaired);

        // Lowering the first cap is immediate. The nine new raises share one
        // timelock boundary and each points at a distinct real ERC-4626 leaf.
        vm.prank(CURATOR);
        cv.submitCap(address(dvPaired), perLeaf);
        vm.prank(OWNER);
        usdc.mint(KEEPER, 100_000e18);

        vm.startPrank(KEEPER);
        usdc.approve(address(dvFactory), type(uint256).max);
        for (uint256 i = 1; i < 10; ++i) {
            GasTailVenue market = new GasTailVenue(IERC20(address(usdc)));
            DeploymentVault4626 leaf = DeploymentVault4626(
                dvFactory.createVault(
                    IMPL_ID, address(usdc), "ten-leaf", "ten-leaf", abi.encode(address(market)), DV_SEED
                )
            );
            queue[i] = address(leaf);
        }
        vm.stopPrank();

        for (uint256 i = 1; i < 10; ++i) {
            vm.prank(CURATOR);
            cv.submitCap(queue[i], perLeaf);
        }
        skip(CV_TIMELOCK);
        for (uint256 i = 1; i < 10; ++i) {
            cv.acceptCap(queue[i]);
        }
        vm.prank(CURATOR);
        cv.setSupplyQueue(queue);

        uint256 pid = _openBorrow(ALICE, COLLAT, BORROW);
        _fundRequiredPairedBond(cv, STAKE);
        vm.startPrank(ALICE);
        usdc.approve(address(curatorAllocator), STAKE);
        curatorAllocator.allocate(pid, address(cv), STAKE);
        vm.stopPrank();
        for (uint256 i = 0; i < 10; ++i) {
            assertGt(
                DeploymentVault4626(payable(queue[i])).balanceOf(address(cv)),
                0,
                "fixture: leaf has no borrower capital"
            );
        }

        _makePositionLiquidatable();
        (uint256 debtBefore,,) = cdp.positionDebt(pid, ALICE);
        uint256 sharesBefore = cv.balanceOf(ALICE);

        vm.prank(KEEPER);
        uint256 gasBefore = gasleft();
        cdp.liquidate(pid, ALICE);
        emit log_named_uint("ten-leaf Cdp-authorized recall gas", gasBefore - gasleft());

        (uint256 debtAfter,,) = cdp.positionDebt(pid, ALICE);
        assertLt(debtAfter, debtBefore, "ten-leaf recall offset no debt");
        assertLt(cv.balanceOf(ALICE), sharesBefore, "ten-leaf recall burned no shares");
        assertEq(cdp.globalVenueBannedUntil(address(cv)), 0, "healthy ten-leaf vault banned");
    }

    /// @notice F3 REGRESSION, RESTATED AFTER THE OWNER RULING OF 2026-09-07.
    ///
    ///         The defect: `Cdp._accruePosition` stamps `coverageOf`'s answer
    ///         into `p.coveredAtLastAccrual` UNCONDITIONALLY (`Cdp.sol:4215`)
    ///         and `Cdp.accrue` is PERMISSIONLESS, so a gas-bounded read that
    ///         breaks early is not a harmless under-statement — it is PERSISTED.
    ///         An attacker who sized gas so the walk priced few or no venues
    ///         made the protocol store `covNow ~ 0`, charging the closing window
    ///         in full AND, through the `min(covNow, coveredAtLastAccrual)`
    ///         clamp, the next window too. Once per window, forever, for free.
    ///
    ///         The FIRST fix degraded an incomplete walk to a `lastVenueTotal`
    ///         cache. Measurement (`test/CS3CoverageGas.t.sol`) then showed that
    ///         past THREE real DeploymentVault venues the walk NEVER completes
    ///         inside the 150k envelope, so the "degrade" was not an edge case —
    ///         it was the normal path, and the mark had quietly become a stale
    ///         cache wearing an authoritative face. Owner ruling: delete the
    ///         mark. `coverageOf` is now `depositPrincipal[user]`, one SLOAD.
    ///
    ///         So the property this test pins is now the STRONGER one that
    ///         replaced the cache: coverage is GAS-INDEPENDENT. The capped read
    ///         equals the uncapped read at any fan-out, because there is no walk
    ///         left to starve. The `retrievableCdt` leg stays as the fixture's
    ///         own proof that the 150k envelope really does bind a bounded walk
    ///         here — it still has one, and it still truncates.
    function test_F3_gasConstrainedCoverageRead_isGasIndependent() public {
        // Spread the deposit over a SIX-venue fan-out so the
        // `VENUE_PROBE_GAS_FLOOR` actually binds inside 150k.
        uint256 cap = STAKE / 6;
        vm.prank(CURATOR);
        cv.submitCap(address(dvPaired), cap); // a LOWER cap applies immediately

        address[] memory q = new address[](6);
        q[0] = address(dvPaired);
        for (uint256 i = 1; i < 6; i++) {
            q[i] = address(_addDvVenue(cap));
        }
        vm.prank(CURATOR);
        cv.setSupplyQueue(q);

        uint256 pid = _openBorrow(ALICE, COLLAT, BORROW);
        _fundRequiredPairedBond(cv, STAKE);
        vm.startPrank(ALICE);
        usdc.approve(address(curatorAllocator), STAKE);
        curatorAllocator.allocate(pid, address(cv), STAKE);
        vm.stopPrank();

        uint256 principal = cv.depositPrincipal(ALICE);
        assertGt(principal, 0, "the borrower is genuinely covered");
        assertEq(cv.coverageOf(ALICE), principal, "coverage IS the flow ledger");

        // The envelope really does bind a bounded walk at this fan-out: the
        // liquidity probe, which still walks, visibly loses value under it.
        uint256 retrCapped = _cappedUint(abi.encodeCall(cv.retrievableCdt, (ALICE)));
        assertLt(
            retrCapped,
            cv.retrievableCdt(ALICE),
            "fixture: the 150k envelope must actually truncate a bounded walk here"
        );

        // ...and the PERSISTED read is completely unaffected by it.
        uint256 covCapped = _cappedUint(abi.encodeCall(cv.coverageOf, (ALICE)));
        assertEq(covCapped, principal, "F3: a gas-starved coverage read loses NOTHING");
        assertEq(cdp.positionCoverage(pid), principal, "and the Cdp sees the full figure");

        // The economic consequence: window 1 warms the snapshot at full rate,
        // window 2 is free. Pre-fix, a gas-starved accrue would have stamped
        // ~0 and charged window 2 in full as well.
        skip(30 days);
        cdp.accrue(ALICE, _idArr(pid));
        (uint256 d1,,) = cdp.positionDebt(pid, ALICE);
        skip(30 days);
        cdp.accrue(ALICE, _idArr(pid));
        (uint256 d2,,) = cdp.positionDebt(pid, ALICE);
        assertEq(d2, d1, "F3: the covered window accrues zero, so nothing was zero-stamped");
    }

    function test_autoBind_repeatAllocationUpdatesOnePointer() public {
        uint256 pid = _openBorrow(ALICE, COLLAT, BORROW);
        _fundRequiredPairedBond(cv, STAKE / 2);
        vm.startPrank(ALICE);
        usdc.approve(address(curatorAllocator), STAKE);
        curatorAllocator.allocate(pid, address(cv), STAKE / 2);
        vm.stopPrank();
        _fundRequiredPairedBond(cv, STAKE / 2);
        vm.startPrank(ALICE);
        curatorAllocator.allocate(pid, address(cv), STAKE / 2);
        vm.stopPrank();

        assertEq(cdp.deployedToLength(pid), 1, "repeat allocation duplicated recall pointer");
        assertEq(cdp.positionCoverage(pid), STAKE, "coverage did not follow measured principal");
        assertEq(cdp.getDeployedTo(pid)[0].deployedAmount, STAKE, "pointer amount not refreshed");
    }

    function test_autoBind_rejectsCrossPositionAndRollsBackAllocation() public {
        uint256 first = _openBorrow(ALICE, COLLAT, BORROW);
        uint256 second = _openBorrow(ALICE, COLLAT, BORROW);
        _fundRequiredPairedBond(cv, STAKE / 2);
        vm.startPrank(ALICE);
        usdc.approve(address(curatorAllocator), STAKE);
        curatorAllocator.allocate(first, address(cv), STAKE / 2);
        uint256 balanceBefore = usdc.balanceOf(ALICE);
        uint256 sharesBefore = cv.balanceOf(ALICE);
        uint256 principalBefore = curatorAllocator.principalOf(ALICE, address(cv));
        vm.expectRevert(
            abi.encodeWithSelector(CuratorAllocator.PositionBindingMismatch.selector, ALICE, address(cv), first, second)
        );
        curatorAllocator.allocate(second, address(cv), STAKE / 2);
        vm.stopPrank();

        assertEq(usdc.balanceOf(ALICE), balanceBefore, "failed bind spent user assets");
        assertEq(cv.balanceOf(ALICE), sharesBefore, "failed bind minted shares");
        assertEq(curatorAllocator.principalOf(ALICE, address(cv)), principalBefore, "failed bind changed principal");
        assertEq(cdp.deployedToLength(second), 0, "failed bind wrote second pointer");
    }

    function test_allocateFor_requiresOperatorAndAttributesRouterFundsToUser() public {
        uint256 pid = _openBorrow(ALICE, COLLAT, BORROW);
        uint256 amount = STAKE / 4;
        _fundRequiredPairedBond(cv, amount);
        vm.prank(OWNER);
        usdc.mint(KEEPER, amount * 2);
        vm.prank(OWNER);
        usdc.mint(BOB, amount);
        vm.startPrank(BOB);
        usdc.approve(address(curatorAllocator), amount);
        vm.expectRevert(abi.encodeWithSelector(Cdp.PositionNotFound.selector, pid));
        curatorAllocator.allocateFor(pid, BOB, address(cv), amount);
        vm.stopPrank();
        assertEq(curatorAllocator.principalOf(BOB, address(cv)), 0, "wrong owner persisted");

        vm.prank(KEEPER);
        usdc.approve(address(curatorAllocator), amount * 2);

        vm.prank(KEEPER);
        vm.expectRevert(Cdp.NotPositionOwner.selector);
        curatorAllocator.allocateFor(pid, ALICE, address(cv), amount);
        assertEq(curatorAllocator.principalOf(ALICE, address(cv)), 0, "unauthorized bind persisted");

        vm.prank(ALICE);
        cdp.setPositionOperator(KEEPER, true);
        uint256 payerBefore = usdc.balanceOf(KEEPER);
        vm.prank(KEEPER);
        curatorAllocator.allocateFor(pid, ALICE, address(cv), amount);

        assertEq(usdc.balanceOf(KEEPER), payerBefore - amount, "operator was not the payer");
        assertGt(cv.balanceOf(ALICE), 0, "user did not receive shares");
        assertEq(curatorAllocator.principalOf(ALICE, address(cv)), amount, "wrong beneficiary");
        assertEq(cdp.positionCoverage(pid), amount, "operator allocation was not covered");
    }

    function test_cdpBindingCallbacksRejectNonAllocator() public {
        uint256 pid = _openBorrow(ALICE, COLLAT, BORROW);
        vm.expectRevert(abi.encodeWithSelector(Cdp.NotCuratorAllocator.selector, address(this)));
        cdp.bindCuratorAllocation(pid, ALICE, address(cv), ALICE);
        vm.expectRevert(abi.encodeWithSelector(Cdp.NotCuratorAllocator.selector, address(this)));
        cdp.syncCuratorPrincipal(pid, ALICE, address(cv));
    }

    function test_fullBurnUnbindsAndAllowsRebindToAnotherPosition() public {
        uint256 first = _openBorrow(ALICE, COLLAT, BORROW);
        uint256 second = _openBorrow(ALICE, COLLAT, BORROW);
        _fundRequiredPairedBond(cv, STAKE / 2);
        vm.startPrank(ALICE);
        usdc.approve(address(curatorAllocator), STAKE);
        uint256 shares = curatorAllocator.allocate(first, address(cv), STAKE / 2);
        vm.stopPrank();

        vm.prank(ALICE);
        curatorAllocator.unwind(address(cv), shares);
        assertEq(curatorAllocator.principalOf(ALICE, address(cv)), 0, "principal survived full burn");
        assertEq(curatorAllocator.boundPositionOf(ALICE, address(cv)), 0, "allocator binding survived");
        assertEq(cdp.venueCoverageClaimedBy(ALICE, address(cv)), 0, "Cdp stamp survived");
        assertEq(cdp.deployedToLength(first), 0, "recall pointer survived");

        _fundRequiredPairedBond(cv, STAKE / 2);
        vm.startPrank(ALICE);
        usdc.approve(address(curatorAllocator), STAKE / 2);
        curatorAllocator.allocate(second, address(cv), STAKE / 2);
        vm.stopPrank();
        assertEq(curatorAllocator.boundPositionOf(ALICE, address(cv)), second, "rebind failed");
        assertEq(cdp.deployedToLength(second), 1, "new recall pointer missing");
    }

    /// @notice A terminal Cdp close must not strand CuratorVault exits. Live
    ///         principal stays bound to the closed position until the final
    ///         share is burned, then both ledgers release it for reuse.
    function test_closedPosition_partialUnwindKeepsBindingUntilFinalZeroThenRebinds() public {
        uint256 first = _openBorrow(ALICE, COLLAT, BORROW);
        uint256 second = _openBorrow(ALICE, COLLAT, BORROW);
        _fundRequiredPairedBond(cv, STAKE);
        vm.startPrank(ALICE);
        usdc.approve(address(curatorAllocator), STAKE);
        curatorAllocator.allocate(first, address(cv), STAKE);
        vm.stopPrank();

        // Prevent the liquidation from recalling the vault, leaving live
        // allocator principal after the position itself closes terminally.
        vm.prank(address(engine));
        cdp.markVenueLiquidationFailed(first, address(cv));
        _makePositionLiquidatable();
        _mockFullLiquidationResult(first, ALICE);
        vm.prank(KEEPER);
        cdp.liquidate(first, ALICE);
        vm.clearMockedCalls();

        uint256[] memory ids = _idArr(first);
        vm.expectRevert(abi.encodeWithSelector(Cdp.PositionNotFound.selector, first));
        cdp.accrue(ALICE, ids);
        uint256 liveShares = curatorAllocator.shareOf(ALICE, address(cv));
        assertGt(liveShares, 1, "fixture: no shares survived terminal close");
        assertEq(curatorAllocator.boundPositionOf(ALICE, address(cv)), first, "binding released early");

        vm.prank(ALICE);
        curatorAllocator.unwind(address(cv), liveShares / 2);
        assertGt(curatorAllocator.principalOf(ALICE, address(cv)), 0, "partial exit zeroed principal");
        assertEq(curatorAllocator.boundPositionOf(ALICE, address(cv)), first, "partial exit released binding");
        assertEq(cdp.venueCoverageClaimedBy(ALICE, address(cv)), first, "partial exit cleared stamp");

        vm.startPrank(ALICE);
        usdc.approve(address(curatorAllocator), 1e18);
        vm.expectRevert(
            abi.encodeWithSelector(CuratorAllocator.PositionBindingMismatch.selector, ALICE, address(cv), first, second)
        );
        curatorAllocator.allocate(second, address(cv), 1e18);
        vm.stopPrank();

        uint256 remainingShares = curatorAllocator.shareOf(ALICE, address(cv));
        vm.prank(ALICE);
        curatorAllocator.unwind(address(cv), remainingShares);
        assertEq(curatorAllocator.principalOf(ALICE, address(cv)), 0, "final exit left principal");
        assertEq(curatorAllocator.boundPositionOf(ALICE, address(cv)), 0, "final exit left binding");
        assertEq(cdp.venueCoverageClaimedBy(ALICE, address(cv)), 0, "final exit left stamp");
        assertEq(cdp.deployedToLength(first), 0, "final exit left stale recall pointer");

        vm.warp(cdp.globalVenueBannedUntil(address(cv)) + 1);
        _fundRequiredPairedBond(cv, 1e18);
        vm.startPrank(ALICE);
        usdc.approve(address(curatorAllocator), 1e18);
        curatorAllocator.allocate(second, address(cv), 1e18);
        vm.stopPrank();
        assertEq(curatorAllocator.boundPositionOf(ALICE, address(cv)), second, "rebind failed");
    }

    function test_maxThreeAutoBindings_fourthCallbackRollsBackDeposit() public {
        uint256 pid = _openBorrow(ALICE, COLLAT, BORROW);
        CuratorVault[4] memory vaults;
        for (uint256 i = 0; i < 4; ++i) {
            vaults[i] = _newIdleCuratorVault(bytes32(i + 1));
            _fundRequiredPairedBond(vaults[i], 1e18);
        }

        vm.startPrank(ALICE);
        usdc.approve(address(curatorAllocator), 4e18);
        for (uint256 i = 0; i < 3; ++i) {
            curatorAllocator.allocate(pid, address(vaults[i]), 1e18);
        }
        uint256 balanceBefore = usdc.balanceOf(ALICE);
        vm.expectRevert(
            abi.encodeWithSelector(Cdp.TooManyDeploymentVenues.selector, cdp.MAX_DEPLOYMENT_VENUES_PER_POSITION())
        );
        curatorAllocator.allocate(pid, address(vaults[3]), 1e18);
        vm.stopPrank();

        assertEq(cdp.deployedToLength(pid), 3, "pointer cap not enforced");
        assertEq(usdc.balanceOf(ALICE), balanceBefore, "callback failure spent assets");
        assertEq(vaults[3].balanceOf(ALICE), 0, "callback failure minted shares");
        assertEq(curatorAllocator.principalOf(ALICE, address(vaults[3])), 0, "callback failure booked principal");
    }

    function test_positionCoverageReadsAllocatorWithoutCallingVaultCoverage() public {
        uint256 pid = _openBorrow(ALICE, COLLAT, BORROW);
        _fundRequiredPairedBond(cv, STAKE / 2);
        vm.startPrank(ALICE);
        usdc.approve(address(curatorAllocator), STAKE / 2);
        curatorAllocator.allocate(pid, address(cv), STAKE / 2);
        vm.stopPrank();

        vm.mockCallRevert(address(cv), abi.encodeCall(cv.coverageOf, (ALICE)), bytes("vault coverage forbidden"));
        assertEq(
            cdp.positionCoverage(pid),
            curatorAllocator.principalOf(ALICE, address(cv)),
            "Cdp consulted vault coverage instead of allocator principal"
        );
    }

    function _fundRequiredPairedBond(CuratorVault vault, uint256 incoming) internal {
        // The default paired token is 18-decimal USDC in this fixture, so
        // native incoming assets equal canonical AUM; no other decimals are modeled.
        assertEq(usdc.decimals(), 18, "fixture: paired token must use 18 decimals");
        assertEq(vault.asset(), address(usdc), "fixture: expected paired vault");
        assertEq(registry.redemptionExposure(address(vault)), 0, "fixture: no existing redemption exposure");
        CuratorBondEscrow escrow = CuratorBondEscrow(cvFactory.bondEscrowOf(address(vault)));
        uint256 required = escrow.requiredBondForAum(registry.trackedAum(address(vault)) + incoming);
        uint256 backed = escrow.backedBond();
        if (backed < required) {
            uint256 shortfall = required - backed;
            vm.prank(OWNER);
            usdc.mint(CURATOR, shortfall);
            uint256 beforeBalance = usdc.balanceOf(address(escrow));
            vm.startPrank(CURATOR);
            usdc.approve(address(escrow), shortfall);
            escrow.contribute(shortfall);
            vm.stopPrank();
            assertEq(
                usdc.balanceOf(address(escrow)) - beforeBalance, shortfall, "physical paired coverage contribution"
            );
        }
        assertGe(escrow.backedBond(), required, "real paired coverage established");
    }

    /// @dev Static-call `data` on the CuratorVault under exactly the envelope
    ///      `Cdp._positionCoverage` allows (`VENUE_VIEW_GAS_LIMIT` = 150k).
    function _cappedUint(bytes memory data) internal view returns (uint256) {
        (bool ok, bytes memory ret) = address(cv).staticcall{gas: 150_000}(data);
        require(ok && ret.length == 32, "capped view failed");
        return abi.decode(ret, (uint256));
    }

    function _addDvVenue(uint256 cap) internal returns (DeploymentVault4626 d) {
        MockExternalVenue ev = new MockExternalVenue(IERC20(address(usdc)));
        vm.prank(OWNER);
        usdc.mint(KEEPER, DV_SEED);
        vm.prank(KEEPER);
        d = DeploymentVault4626(
            dvFactory.createVault(IMPL_ID, address(usdc), "dvUSD", "dvUSD", abi.encode(address(ev)), DV_SEED)
        );
        vm.prank(CURATOR);
        cv.submitCap(address(d), cap);
        skip(CV_TIMELOCK);
        cv.acceptCap(address(d));
    }

    function _newIdleCuratorVault(bytes32 salt) internal returns (CuratorVault v) {
        CuratorVault.CoreParams memory p = CuratorVault.CoreParams({
            owner: OWNER,
            asset: address(usdc),
            name: "idle",
            symbol: "idle",
            cdt: address(cdt),
            registry: address(registry),
            drawTracker: address(tm),
            revenueDistributor: REVDIST_SINK,
            timelock: CV_TIMELOCK,
            bufferTargetWad: 0
        });
        v = CuratorVault(payable(cvFactory.createCuratorVault(p, salt)));
        vm.startPrank(OWNER);
        v.setCdpContract(address(cdp));
        v.setCurator(CURATOR);
        vm.stopPrank();
        vm.prank(CURATOR);
        v.acceptCurator();
        vm.prank(OWNER);
        v.renounceOwnership();
        registry.list(address(v));
    }

    function _mockFullLiquidationResult(uint256 positionId, address user) internal {
        bytes32[] memory noDenoms = new bytes32[](0);
        uint256[] memory noAmounts = new uint256[](0);
        vm.mockCall(
            address(engine),
            abi.encodeWithSelector(engine.lastLiquidationResult.selector),
            abi.encode(positionId, user, 0, true, true, false, noDenoms, noAmounts)
        );
    }

    function _idArr(uint256 pid) internal pure returns (uint256[] memory ids) {
        ids = new uint256[](1);
        ids[0] = pid;
    }
}
