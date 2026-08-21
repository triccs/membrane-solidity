// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {LtvDisco, IAuctionForLtvDisco} from "../contracts/LtvDisco.sol";
import {FrontendLens} from "../contracts/lens/FrontendLens.sol";
import {ICdpAuctionShortfallHandler} from "../contracts/interfaces/IPhaseD.sol";
import {MembraneToken} from "../contracts/lib/Tokenfactory.sol";
import {MembraneConstants} from "../contracts/lib/Constants.sol";
import {MembraneAccessControl} from "../contracts/lib/AccessControl.sol";
import {PointsSystem} from "../contracts/PointsSystem.sol";

/// @title MockAuction
/// @notice Records `startMBRNSale` calls for assertions.
contract MockAuction is IAuctionForLtvDisco {
    struct Call {
        uint256 maxCdt;
        bytes32 asset;
        uint256 mbrnAllocation;
    }

    Call public lastCall;
    uint256 public callCount;

    function startMBRNSale(uint256 maxCdt, bytes32 asset, uint256 mbrnAllocation) external {
        lastCall = Call({maxCdt: maxCdt, asset: asset, mbrnAllocation: mbrnAllocation});
        ++callCount;
    }
}

/// @title MockCdp
/// @notice Records `handleAuctionShortfall` callbacks.
contract MockCdp is ICdpAuctionShortfallHandler {
    bytes32 public lastAsset;
    uint256 public lastShortfall;
    uint256 public callCount;

    function handleAuctionShortfall(bytes32 asset, uint256 shortfall) external {
        lastAsset = asset;
        lastShortfall = shortfall;
        ++callCount;
    }
}

/// @title MockDiscoPoints
/// @notice Points stand-in for the fee-sacrifice tests. The award hooks are
///         best-effort try-calls in `_claimRevenue` and only need to not
///         revert; `sacrificeRatioWad` is read via a HARD view call by the
///         payer (`_sacrificeOf`), so the public-mapping getter must exist.
contract MockDiscoPoints {
    mapping(address => mapping(PointsSystem.Class => uint256)) public sacrificeRatioWad;

    // Award recorders (asserting the FULL pre-sacrifice values keep flowing).
    address public lastManager;
    uint256 public lastManagerValue;
    address public lastLender;
    uint256 public lastLenderValue;
    address public lastAffiliate;
    uint256 public lastAffiliateValue;
    PointsSystem.Class public lastAffiliateClass;

    function setSacrifice(address user, PointsSystem.Class class_, uint256 r) external {
        sacrificeRatioWad[user][class_] = r;
    }

    function awardManagerFee(address manager, uint256 dollarValue) external {
        lastManager = manager;
        lastManagerValue = dollarValue;
    }

    function awardLenderRevenue(address lender, uint256 dollarValue) external {
        lastLender = lender;
        lastLenderValue = dollarValue;
    }

    function awardAffiliateFee(address affiliate, uint256 dollarValue, PointsSystem.Class class_)
        external
    {
        lastAffiliate = affiliate;
        lastAffiliateValue = dollarValue;
        lastAffiliateClass = class_;
    }
}

contract LtvDiscoTest is Test {
    LtvDisco internal disco;
    MembraneToken internal mbrn;
    MembraneToken internal cdt;
    MockAuction internal auction;
    MockCdp internal cdp;

    address internal constant OWNER = address(0xA11CE);
    address internal constant GOV = address(0xB0B);
    address internal constant ALICE = address(0xA1);
    address internal constant BOB = address(0xB2);
    address internal constant MANAGER = address(0xCAFE);
    address internal constant ACQ = address(0xACC);
    address internal constant REVDIST = address(0xDEC);
    address internal constant BUYER = address(0xBEEF);

    bytes32 internal constant ATOM = bytes32("uatom");
    bytes32 internal constant OSMO = bytes32("uosmo");

    function setUp() public {
        mbrn = new MembraneToken("MBRN", "MBRN", OWNER);
        cdt = new MembraneToken("CDT", "CDT", OWNER);

        LtvDisco.Config memory cfg = LtvDisco.Config({
            minimumDeposit: 1e18,
            unstakingPeriod: 14 days,
            unstakeExecutionWindow: 2 days,
            ltvSwitchingPeriod: 14 days,
            ltvSwitchingExecutionWindow: 2 days,
            managerFeeChangePeriod: 14 days,
            managerFeeChangeExecutionWindow: 2 days,
            affiliateFee: 1e16, // 1%
            maxManagementFee: 25e16 // 25%
        });
        disco = new LtvDisco(OWNER, GOV, IERC20(address(mbrn)), IERC20(address(cdt)), cfg);

        auction = new MockAuction();
        cdp = new MockCdp();

        vm.startPrank(OWNER);
        // Phase O Stream 3.A — fold the 7 cross-organ setters into one
        // `initialize`. Stream-1 fields default to zero (not exercised here).
        address[] memory emptyQuotes;
        disco.initialize(
            ACQ,                  // acquisition
            address(auction),     // auction
            address(cdp),         // cdp
            address(0),           // collateralStream1
            address(0),           // emissionsVoting
            address(0),           // liquidationEngine
            address(0),           // oracleStream1
            address(0),           // pointsSystem
            emptyQuotes,          // quoteTokens
            REVDIST,              // revenueDistributor
            address(0),           // v3FactoryStream1
            address(0)            // wethStream1
        );

        // Mint MBRN supply for test users.
        bytes32 minter = mbrn.MINTER_ROLE();
        mbrn.grantRole(minter, OWNER);
        mbrn.mint(ALICE, 1_000_000e18);
        mbrn.mint(BOB, 1_000_000e18);
        mbrn.mint(ACQ, 1_000_000e18);

        bytes32 cdtMinter = cdt.MINTER_ROLE();
        cdt.grantRole(cdtMinter, OWNER);
        cdt.mint(REVDIST, 1_000_000e18);
        vm.stopPrank();

        // Approvals.
        vm.prank(ALICE);
        mbrn.approve(address(disco), type(uint256).max);
        vm.prank(BOB);
        mbrn.approve(address(disco), type(uint256).max);
        vm.prank(ACQ);
        mbrn.approve(address(disco), type(uint256).max);
        vm.prank(REVDIST);
        cdt.approve(address(disco), type(uint256).max);
    }

    // -----------------------------------------------------------------
    // Construction / config
    // -----------------------------------------------------------------

    function test_constructor_reverts_below_unstaking_floor() public {
        LtvDisco.Config memory bad = _goodCfg();
        bad.unstakingPeriod = 1 days;
        vm.expectRevert(
            abi.encodeWithSelector(LtvDisco.TimePeriodBelowFloor.selector, 1 days, MembraneConstants.MIN_UNSTAKING_PERIOD_S)
        );
        new LtvDisco(OWNER, GOV, IERC20(address(mbrn)), IERC20(address(cdt)), bad);
    }

    function test_constructor_reverts_below_switching_floor() public {
        LtvDisco.Config memory bad = _goodCfg();
        bad.ltvSwitchingPeriod = 1 days;
        vm.expectRevert(
            abi.encodeWithSelector(LtvDisco.TimePeriodBelowFloor.selector, 1 days, MembraneConstants.MIN_SWITCHING_PERIOD_S)
        );
        new LtvDisco(OWNER, GOV, IERC20(address(mbrn)), IERC20(address(cdt)), bad);
    }

    function test_constructor_reverts_below_fee_change_floor() public {
        LtvDisco.Config memory bad = _goodCfg();
        bad.managerFeeChangePeriod = 1 days;
        vm.expectRevert(
            abi.encodeWithSelector(LtvDisco.TimePeriodBelowFloor.selector, 1 days, MembraneConstants.MIN_SWITCHING_PERIOD_S)
        );
        new LtvDisco(OWNER, GOV, IERC20(address(mbrn)), IERC20(address(cdt)), bad);
    }

    function test_constructor_reverts_max_mgmt_too_high() public {
        // MAX_MAX_MGT_FEE is now 100% (1e18) — the cap is enforced against
        // values strictly above 100%. Per the "DECREASE-INSTANT,
        // INCREASE-TIMELOCKED" discipline at the per-manager level, the
        // global ceiling is intentionally permissive.
        LtvDisco.Config memory bad = _goodCfg();
        uint256 over = MembraneConstants.MAX_MAX_MGT_FEE + 1;
        bad.maxManagementFee = over;
        vm.expectRevert(
            abi.encodeWithSelector(LtvDisco.FeeAboveCap.selector, over, MembraneConstants.MAX_MAX_MGT_FEE)
        );
        new LtvDisco(OWNER, GOV, IERC20(address(mbrn)), IERC20(address(cdt)), bad);
    }

    function test_constructor_reverts_affiliate_too_high() public {
        LtvDisco.Config memory bad = _goodCfg();
        bad.affiliateFee = 10e16;
        vm.expectRevert(
            abi.encodeWithSelector(LtvDisco.AffiliateFeeAboveCap.selector, 10e16, MembraneConstants.MAX_AFFILIATE_FEE)
        );
        new LtvDisco(OWNER, GOV, IERC20(address(mbrn)), IERC20(address(cdt)), bad);
    }

    function test_constructor_reverts_zero_token() public {
        LtvDisco.Config memory cfg = _goodCfg();
        vm.expectRevert(LtvDisco.InvalidConfig.selector);
        new LtvDisco(OWNER, GOV, IERC20(address(0)), IERC20(address(cdt)), cfg);
    }

    function test_constructor_reverts_zero_cdt() public {
        LtvDisco.Config memory cfg = _goodCfg();
        vm.expectRevert(LtvDisco.InvalidConfig.selector);
        new LtvDisco(OWNER, GOV, IERC20(address(mbrn)), IERC20(address(0)), cfg);
    }

    // -----------------------------------------------------------------
    // submitDeposit
    // -----------------------------------------------------------------

    function test_submitDeposit_creates_deposit_and_indexes() public {
        vm.prank(ALICE);
        bytes32 key = disco.submitDeposit(ATOM, 0, 100e18, address(0), MANAGER, address(0));

        assertEq(disco.assetTotalMbrn(ATOM), 100e18);
        assertEq(disco.assetTotalVT(ATOM), 100e18);
        assertEq(disco.assetOfDeposit(key), ATOM);
        assertEq(mbrn.balanceOf(address(disco)), 100e18);

        // user_deposits index.
        assertEq(disco.userDepositKeysLength(ALICE, ATOM), 1);
        assertEq(disco.userDepositKeysAt(ALICE, ATOM, 0), key);

        // managed_deposits index.
        assertEq(disco.managedDepositKeysLength(MANAGER), 1);
    }

    // -----------------------------------------------------------------
    // HP-40 skin-in-the-game metric (W5)
    // -----------------------------------------------------------------

    function test_managerSkin_ownAndManagedTvlAndRatio() public {
        // Fund MANAGER so it can stake its OWN capital under its management.
        vm.prank(OWNER);
        mbrn.mint(MANAGER, 1_000_000e18);
        vm.prank(MANAGER);
        mbrn.approve(address(disco), type(uint256).max);

        // MANAGER stakes 100 of its own capital (user==manager ⇒ counts as skin).
        vm.prank(MANAGER);
        bytes32 ownKey = disco.submitDeposit(ATOM, 0, 100e18, address(0), MANAGER, address(0));
        // ALICE stakes 300 under MANAGER (managed TVL, NOT the manager's skin).
        vm.prank(ALICE);
        bytes32 aliceKey = disco.submitDeposit(ATOM, 0, 300e18, address(0), MANAGER, address(0));

        FrontendLens lens = new FrontendLens(address(0), address(0), address(0));
        (uint256 own, uint256 tvl, uint256 skin) = lens.managerSkin(address(disco), MANAGER);
        uint256 ownExp = disco.depositBalanceOf(ownKey);
        uint256 tvlExp = ownExp + disco.depositBalanceOf(aliceKey);
        assertEq(own, ownExp, "own capital = manager's own deposit");
        assertEq(tvl, tvlExp, "managed TVL = all managed deposits");
        assertEq(skin, (ownExp * 1e18) / tvlExp, "skin = own/managed WAD");
        assertApproxEqAbs(skin, 25e16, 1e12, "100/400 == 25%");
    }

    function test_managerSkin_zeroWhenManagesNothing() public {
        FrontendLens lens = new FrontendLens(address(0), address(0), address(0));
        (uint256 own, uint256 tvl, uint256 skin) = lens.managerSkin(address(disco), BOB);
        assertEq(own, 0);
        assertEq(tvl, 0);
        assertEq(skin, 0, "no managed TVL => ratio 0, not a divide-by-zero");
    }

    function test_submitDeposit_reverts_below_minimum() public {
        vm.prank(ALICE);
        vm.expectRevert(abi.encodeWithSelector(LtvDisco.BelowMinimumDeposit.selector, 1e17, 1e18));
        disco.submitDeposit(ATOM, 0, 1e17, address(0), address(0), address(0));
    }

    function test_submitDeposit_reverts_zero_amount() public {
        vm.prank(ALICE);
        vm.expectRevert(LtvDisco.ZeroAmount.selector);
        disco.submitDeposit(ATOM, 0, 0, address(0), address(0), address(0));
    }

    function test_submitDeposit_reverts_when_asset_frozen() public {
        _seed(ALICE, ATOM, 100e18);
        vm.prank(address(cdp));
        disco.queueAuction(ATOM, 50e18);
        vm.prank(ALICE);
        vm.expectRevert(abi.encodeWithSelector(LtvDisco.AssetFrozenForAuction.selector, ATOM));
        disco.submitDeposit(ATOM, 0, 100e18, address(0), address(0), address(0));
    }

    function test_submitDeposit_user_param_owns_deposit() public {
        vm.prank(ALICE);
        bytes32 key = disco.submitDeposit(ATOM, 0, 100e18, BOB, address(0), address(0));
        // 8-tuple after audit LTV-Mn-03 removed the unused `compoundClaims`
        // slot. Order: user, manager, depositor, revenueDestination,
        // vaultTokens, lastClaimedAt, startTime, exists.
        (address user,,,, uint256 vt,,, bool exists) = disco.backingDeposits(key);
        assertEq(user, BOB);
        assertEq(vt, 100e18);
        assertTrue(exists);
        // BOB is indexed in user_deposits[BOB][ATOM].
        assertEq(disco.userDepositKeysLength(BOB, ATOM), 1);
        assertEq(disco.userDepositKeysLength(ALICE, ATOM), 0);
    }

    // -----------------------------------------------------------------
    // requestUnstake / completeUnstake
    // -----------------------------------------------------------------

    function test_requestUnstake_creates_request() public {
        bytes32 key = _seed(ALICE, ATOM, 100e18);
        vm.prank(ALICE);
        bytes32 reqKey = disco.requestUnstake(key, 50e18);

        (
            bytes32 dKey,
            address u,
            uint256 vt,
            uint256 created,
            uint256 unlockT,
            uint256 expireT,
            bool active
        ) = disco.unstakeRequests(reqKey);
        assertEq(dKey, key);
        assertEq(u, ALICE);
        assertEq(vt, 50e18);
        assertEq(unlockT, created + 14 days);
        assertEq(expireT, unlockT + 2 days);
        assertTrue(active);
    }

    function test_requestUnstake_reverts_not_owner() public {
        bytes32 key = _seed(ALICE, ATOM, 100e18);
        vm.prank(BOB);
        vm.expectRevert(LtvDisco.NotOwnerOrManager.selector);
        disco.requestUnstake(key, 50e18);
    }

    function test_requestUnstake_reverts_when_frozen() public {
        bytes32 key = _seed(ALICE, ATOM, 100e18);
        vm.prank(address(cdp));
        disco.queueAuction(ATOM, 50e18);
        vm.prank(ALICE);
        vm.expectRevert(abi.encodeWithSelector(LtvDisco.AssetFrozenForAuction.selector, ATOM));
        disco.requestUnstake(key, 50e18);
    }

    function test_requestUnstake_reverts_unknown_key() public {
        vm.prank(ALICE);
        vm.expectRevert(abi.encodeWithSelector(LtvDisco.DepositMissing.selector, bytes32("nope")));
        disco.requestUnstake(bytes32("nope"), 1);
    }

    function test_requestUnstake_reverts_zero() public {
        bytes32 key = _seed(ALICE, ATOM, 100e18);
        vm.prank(ALICE);
        vm.expectRevert(LtvDisco.ZeroAmount.selector);
        disco.requestUnstake(key, 0);
    }

    function test_completeUnstake_pays_out_after_window() public {
        bytes32 key = _seed(ALICE, ATOM, 100e18);
        uint256 prevBal = mbrn.balanceOf(ALICE);
        vm.prank(ALICE);
        bytes32 reqKey = disco.requestUnstake(key, 60e18);

        vm.warp(block.timestamp + 14 days + 1);
        disco.completeUnstake(reqKey);
        assertEq(mbrn.balanceOf(ALICE) - prevBal, 60e18);
        assertEq(disco.assetTotalMbrn(ATOM), 40e18);
    }

    function test_completeUnstake_drains_deposit_when_zero() public {
        bytes32 key = _seed(ALICE, ATOM, 100e18);
        vm.prank(ALICE);
        bytes32 reqKey = disco.requestUnstake(key, 100e18);
        vm.warp(block.timestamp + 14 days + 1);
        disco.completeUnstake(reqKey);
        // 8-tuple after audit LTV-Mn-03 removed `compoundClaims`. The
        // `exists` field is now at position 8 (zero-indexed: 7).
        (,,,,,,, bool exists) = disco.backingDeposits(key);
        assertFalse(exists);
        assertEq(disco.userDepositKeysLength(ALICE, ATOM), 0);
    }

    function test_completeUnstake_reverts_before_window() public {
        bytes32 key = _seed(ALICE, ATOM, 100e18);
        vm.prank(ALICE);
        bytes32 reqKey = disco.requestUnstake(key, 50e18);
        vm.expectRevert();
        disco.completeUnstake(reqKey);
    }

    function test_completeUnstake_reverts_after_window() public {
        bytes32 key = _seed(ALICE, ATOM, 100e18);
        vm.prank(ALICE);
        bytes32 reqKey = disco.requestUnstake(key, 50e18);
        vm.warp(block.timestamp + 14 days + 2 days + 1);
        vm.expectRevert();
        disco.completeUnstake(reqKey);
    }

    function test_completeUnstake_reverts_unknown_request() public {
        vm.expectRevert(abi.encodeWithSelector(LtvDisco.UnstakeRequestMissing.selector, bytes32("nope")));
        disco.completeUnstake(bytes32("nope"));
    }

    function test_completeUnstake_reverts_when_frozen() public {
        bytes32 key = _seed(ALICE, ATOM, 100e18);
        vm.prank(ALICE);
        bytes32 reqKey = disco.requestUnstake(key, 50e18);
        vm.warp(block.timestamp + 14 days + 1);
        vm.prank(address(cdp));
        disco.queueAuction(ATOM, 50e18);
        vm.expectRevert(abi.encodeWithSelector(LtvDisco.AssetFrozenForAuction.selector, ATOM));
        disco.completeUnstake(reqKey);
    }

    function test_cancelUnstake_clears_request() public {
        bytes32 key = _seed(ALICE, ATOM, 100e18);
        vm.prank(ALICE);
        bytes32 reqKey = disco.requestUnstake(key, 50e18);
        vm.prank(ALICE);
        disco.cancelUnstake(reqKey);
        (,,,,,, bool active) = disco.unstakeRequests(reqKey);
        assertFalse(active);
    }

    function test_cancelUnstake_reverts_not_owner() public {
        bytes32 key = _seed(ALICE, ATOM, 100e18);
        vm.prank(ALICE);
        bytes32 reqKey = disco.requestUnstake(key, 50e18);
        vm.prank(BOB);
        vm.expectRevert(LtvDisco.NotOwnerOrManager.selector);
        disco.cancelUnstake(reqKey);
    }

    function test_cancelUnstake_reverts_unknown() public {
        vm.expectRevert(abi.encodeWithSelector(LtvDisco.UnstakeRequestMissing.selector, bytes32("nope")));
        disco.cancelUnstake(bytes32("nope"));
    }

    // -----------------------------------------------------------------
    // acquisitionUnstake
    // -----------------------------------------------------------------

    function test_acquisitionUnstake_bypasses_cooldown() public {
        // Acquisition deposits on behalf of ALICE.
        vm.prank(ACQ);
        bytes32 key = disco.submitDeposit(ATOM, 0, 100e18, ALICE, address(0), address(0));

        uint256 prevBal = mbrn.balanceOf(ACQ);
        vm.prank(ACQ);
        disco.acquisitionUnstake(key, 100e18);
        assertEq(mbrn.balanceOf(ACQ) - prevBal, 100e18);
    }

    function test_acquisitionUnstake_reverts_when_not_acquisition() public {
        vm.prank(ACQ);
        bytes32 key = disco.submitDeposit(ATOM, 0, 100e18, ALICE, address(0), address(0));
        vm.prank(ALICE);
        vm.expectRevert(LtvDisco.NotAcquisition.selector);
        disco.acquisitionUnstake(key, 100e18);
    }

    function test_acquisitionUnstake_reverts_when_frozen() public {
        vm.prank(ACQ);
        bytes32 key = disco.submitDeposit(ATOM, 0, 100e18, ALICE, address(0), address(0));
        vm.prank(address(cdp));
        disco.queueAuction(ATOM, 50e18);
        vm.prank(ACQ);
        vm.expectRevert(abi.encodeWithSelector(LtvDisco.AssetFrozenForAuction.selector, ATOM));
        disco.acquisitionUnstake(key, 100e18);
    }

    function test_acquisitionUnstake_reverts_zero() public {
        vm.prank(ACQ);
        bytes32 key = disco.submitDeposit(ATOM, 0, 100e18, ALICE, address(0), address(0));
        vm.prank(ACQ);
        vm.expectRevert(LtvDisco.ZeroAmount.selector);
        disco.acquisitionUnstake(key, 0);
    }

    function test_acquisitionUnstake_reverts_unknown_key() public {
        vm.prank(ACQ);
        vm.expectRevert(abi.encodeWithSelector(LtvDisco.DepositMissing.selector, bytes32("nope")));
        disco.acquisitionUnstake(bytes32("nope"), 1);
    }

    function test_acquisitionUnstake_reverts_when_depositor_mismatch() public {
        // ALICE direct deposit (depositor = ALICE, not ACQ).
        bytes32 key = _seed(ALICE, ATOM, 100e18);
        vm.prank(ACQ);
        vm.expectRevert(LtvDisco.NotAcquisition.selector);
        disco.acquisitionUnstake(key, 100e18);
    }

    function test_depositOnBehalf_reverts_when_not_acquisition() public {
        vm.prank(ALICE);
        vm.expectRevert(LtvDisco.NotAcquisition.selector);
        disco.depositOnBehalf(ATOM, 0, 100e18, ALICE, address(0), address(0));
    }

    function test_depositOnBehalf_routes_through_submit() public {
        vm.prank(ACQ);
        uint256 id = disco.depositOnBehalf(ATOM, 0, 100e18, ALICE, MANAGER, address(0));
        assertGt(id, 0);
        assertEq(disco.userDepositKeysLength(ALICE, ATOM), 1);
        assertEq(disco.assetTotalMbrn(ATOM), 100e18);
    }

    // -----------------------------------------------------------------
    // moveDeposit + lower-LTV intent flow
    // -----------------------------------------------------------------

    function test_moveDeposit_higher_ltv_passes() public {
        bytes32 key = _seed(ALICE, ATOM, 100e18);
        vm.prank(ALICE);
        disco.moveDeposit(key, 5, false);
    }

    function test_moveDeposit_lower_ltv_reverts() public {
        bytes32 key = _seed(ALICE, ATOM, 100e18);
        vm.prank(ALICE);
        vm.expectRevert(LtvDisco.LowerLTVMoveDirectForbidden.selector);
        disco.moveDeposit(key, 5, true);
    }

    function test_moveDeposit_reverts_not_owner_or_manager() public {
        bytes32 key = _seed(ALICE, ATOM, 100e18);
        vm.prank(BOB);
        vm.expectRevert(LtvDisco.NotOwnerOrManager.selector);
        disco.moveDeposit(key, 5, false);
    }

    function test_moveDeposit_reverts_unknown() public {
        vm.expectRevert(abi.encodeWithSelector(LtvDisco.DepositMissing.selector, bytes32("nope")));
        disco.moveDeposit(bytes32("nope"), 5, false);
    }

    function test_lower_ltv_intent_lifecycle() public {
        bytes32 key = _seed(ALICE, ATOM, 100e18);
        vm.prank(ALICE);
        uint256 id = disco.requestLowerLTVMove(key, ATOM, 0, 1, 50e18);
        assertEq(disco.depositLTVIntent(key), id);

        vm.warp(block.timestamp + 14 days + 1);
        disco.executeLowerLTVMove(id);
        assertEq(disco.depositLTVIntent(key), 0);
    }

    function test_lower_ltv_intent_cancel() public {
        bytes32 key = _seed(ALICE, ATOM, 100e18);
        vm.prank(ALICE);
        uint256 id = disco.requestLowerLTVMove(key, ATOM, 0, 1, 50e18);
        vm.prank(ALICE);
        disco.cancelLowerLTVMove(id);
        assertEq(disco.depositLTVIntent(key), 0);
    }

    function test_executeLowerLTVMove_reverts_before_window() public {
        bytes32 key = _seed(ALICE, ATOM, 100e18);
        vm.prank(ALICE);
        uint256 id = disco.requestLowerLTVMove(key, ATOM, 0, 1, 50e18);
        vm.expectRevert();
        disco.executeLowerLTVMove(id);
    }

    function test_executeLowerLTVMove_reverts_unknown() public {
        vm.expectRevert(abi.encodeWithSelector(LtvDisco.IntentMissing.selector, 999));
        disco.executeLowerLTVMove(999);
    }

    function test_cancelLowerLTVMove_reverts_unknown() public {
        vm.expectRevert(abi.encodeWithSelector(LtvDisco.IntentMissing.selector, 999));
        disco.cancelLowerLTVMove(999);
    }

    function test_cancelLowerLTVMove_reverts_not_owner() public {
        bytes32 key = _seed(ALICE, ATOM, 100e18);
        vm.prank(ALICE);
        uint256 id = disco.requestLowerLTVMove(key, ATOM, 0, 1, 50e18);
        vm.prank(BOB);
        vm.expectRevert(LtvDisco.NotOwnerOrManager.selector);
        disco.cancelLowerLTVMove(id);
    }

    function test_requestLowerLTVMove_reverts_not_owner() public {
        bytes32 key = _seed(ALICE, ATOM, 100e18);
        vm.prank(BOB);
        vm.expectRevert(LtvDisco.NotOwnerOrManager.selector);
        disco.requestLowerLTVMove(key, ATOM, 0, 1, 50e18);
    }

    function test_requestLowerLTVMove_reverts_unknown_deposit() public {
        vm.expectRevert(abi.encodeWithSelector(LtvDisco.DepositMissing.selector, bytes32("nope")));
        disco.requestLowerLTVMove(bytes32("nope"), ATOM, 0, 1, 50e18);
    }

    // -----------------------------------------------------------------
    // Manager fee
    // -----------------------------------------------------------------

    function test_manager_fee_decrease_instant() public {
        vm.prank(MANAGER);
        disco.requestManagerFeeChange(0); // already 0; no-op decrease
        assertEq(disco.managerFee(MANAGER), 0);

        // Set up a > 0 baseline by going through the timelock path first.
        vm.prank(MANAGER);
        disco.requestManagerFeeChange(10e16);
        vm.warp(block.timestamp + 14 days + 1);
        disco.executeManagerFeeChange(MANAGER);
        assertEq(disco.managerFee(MANAGER), 10e16);

        // Decrease applies instantly.
        vm.prank(MANAGER);
        disco.requestManagerFeeChange(5e16);
        assertEq(disco.managerFee(MANAGER), 5e16);
    }

    function test_manager_fee_increase_timelocked() public {
        vm.prank(MANAGER);
        disco.requestManagerFeeChange(10e16);
        // Not yet applied.
        assertEq(disco.managerFee(MANAGER), 0);
        // Cannot replay request.
        vm.prank(MANAGER);
        vm.expectRevert(abi.encodeWithSelector(LtvDisco.PendingFeeChangeExists.selector, MANAGER));
        disco.requestManagerFeeChange(15e16);
    }

    function test_manager_fee_change_above_cap_reverts() public {
        vm.prank(MANAGER);
        vm.expectRevert(abi.encodeWithSelector(LtvDisco.FeeAboveCap.selector, 30e16, 25e16));
        disco.requestManagerFeeChange(30e16);
    }

    function test_executeManagerFeeChange_reverts_no_pending() public {
        vm.expectRevert(abi.encodeWithSelector(LtvDisco.PendingFeeChangeMissing.selector, MANAGER));
        disco.executeManagerFeeChange(MANAGER);
    }

    function test_executeManagerFeeChange_reverts_before_window() public {
        vm.prank(MANAGER);
        disco.requestManagerFeeChange(10e16);
        vm.expectRevert();
        disco.executeManagerFeeChange(MANAGER);
    }

    function test_cancelManagerFeeChange_clears() public {
        vm.prank(MANAGER);
        disco.requestManagerFeeChange(10e16);
        vm.prank(MANAGER);
        disco.cancelManagerFeeChange();
        // Re-request now succeeds.
        vm.prank(MANAGER);
        disco.requestManagerFeeChange(10e16);
    }

    function test_cancelManagerFeeChange_reverts_no_pending() public {
        vm.prank(MANAGER);
        vm.expectRevert(abi.encodeWithSelector(LtvDisco.PendingFeeChangeMissing.selector, MANAGER));
        disco.cancelManagerFeeChange();
    }

    // -----------------------------------------------------------------
    // Revenue
    // -----------------------------------------------------------------

    function test_addRevenue_credits_pool() public {
        _seed(ALICE, ATOM, 100e18);
        vm.prank(REVDIST);
        disco.addRevenue(ATOM, 10e18);
        assertEq(disco.revenuePoolOf(ATOM), 10e18);
    }

    function test_addRevenue_reverts_not_revdist() public {
        vm.prank(ALICE);
        vm.expectRevert(LtvDisco.NotRevenueDistributor.selector);
        disco.addRevenue(ATOM, 10e18);
    }

    function test_addRevenue_reverts_zero() public {
        vm.prank(REVDIST);
        vm.expectRevert(LtvDisco.ZeroAmount.selector);
        disco.addRevenue(ATOM, 0);
    }

    function test_claimRevenueForUser_pays_out() public {
        _seed(ALICE, ATOM, 100e18);
        vm.prank(REVDIST);
        disco.addRevenue(ATOM, 10e18);
        uint256 prev = cdt.balanceOf(ALICE);
        uint256 paid = disco.claimRevenueForUser(ALICE, ATOM);
        assertEq(paid, 10e18);
        assertEq(cdt.balanceOf(ALICE) - prev, 10e18);

        // Second claim is a no-op.
        uint256 paid2 = disco.claimRevenueForUser(ALICE, ATOM);
        assertEq(paid2, 0);
    }

    /// @notice REGRESSION (C2): a depositor who joins AFTER revenue has accrued
    ///         must not be able to claim a slice of that pre-existing pool.
    ///         Pre-fix, `revenueClaimedOf[BOB]` defaulted to 0, so BOB's
    ///         `share = pool * bobVt / totalVt` was fully claimable — letting a
    ///         same-block deposit snipe revenue earned entirely by ALICE. The
    ///         fix checkpoints BOB's watermark at deposit time.
    function test_submitDeposit_C2_freshDepositCannotSnipeRevenue() public {
        // ALICE deposits, then revenue accrues to the pool (earned by ALICE).
        _seed(ALICE, ATOM, 100e18);
        vm.prank(REVDIST);
        disco.addRevenue(ATOM, 10e18);

        // BOB deposits an EQUAL stake AFTER the revenue accrued, then claims.
        _seed(BOB, ATOM, 100e18);
        uint256 bobCdtBefore = cdt.balanceOf(BOB);
        uint256 bobPaid = disco.claimRevenueForUser(BOB, ATOM);
        assertEq(bobPaid, 0, "C2: late depositor claims nothing from pre-existing revenue");
        // C2: assert the physical token effect, not just the return value — a
        // zero return must correspond to ZERO CDT actually leaving the disco.
        assertEq(
            cdt.balanceOf(BOB) - bobCdtBefore,
            0,
            "C2: no CDT may transfer to a late depositor for pre-existing revenue"
        );

        // Fresh revenue added after BOB joins IS shared pro-rata (50/50).
        vm.prank(REVDIST);
        disco.addRevenue(ATOM, 4e18);
        uint256 bobCdtBefore2 = cdt.balanceOf(BOB);
        uint256 discoCdtBefore2 = cdt.balanceOf(address(disco));
        uint256 bobPaid2 = disco.claimRevenueForUser(BOB, ATOM);
        assertEq(bobPaid2, 2e18, "C2: late depositor shares only revenue accrued after joining");
        // C2: the returned figure must be backed by a real CDT transfer of the
        // same size OUT of the disco and INTO BOB.
        assertEq(
            cdt.balanceOf(BOB) - bobCdtBefore2,
            2e18,
            "C2: BOB's CDT balance must rise by exactly the claimed 2e18"
        );
        assertEq(
            discoCdtBefore2 - cdt.balanceOf(address(disco)),
            2e18,
            "C2: disco's CDT balance must fall by exactly the paid 2e18"
        );
    }

    function test_claimRevenueForUser_zero_when_no_vt() public {
        uint256 paid = disco.claimRevenueForUser(ALICE, ATOM);
        assertEq(paid, 0);
    }

    function test_addExcessYield_credits_pool() public {
        // A pool needs OUTSTANDING VT before it can take revenue — otherwise
        // the credit is unclaimable (see `test_addExcessYield_reverts_no_claimants`).
        _seed(ALICE, ATOM, 100e18);

        vm.prank(REVDIST);
        disco.addExcessYield(ATOM, 5e18);
        assertEq(disco.excessYieldOf(ATOM), 5e18);
        assertEq(disco.revenuePoolOf(ATOM), 5e18);
    }

    /// @notice REGRESSION: revenue offered for an asset with no vault tokens
    ///         outstanding is REJECTED, not silently absorbed.
    ///
    ///         This test previously asserted the opposite — it credited a
    ///         zero-VT pool and checked the balance landed. That encoded the
    ///         bug: `revenuePoolOf` is claimed as
    ///         `pool * userVt / totalVt - revenueClaimedOf`, and the C2
    ///         watermark bump on deposit raises a fresh depositor's watermark
    ///         by their share of the CURRENT pool. So a credit booked while
    ///         `assetTotalVT == 0` is unreachable by existing holders (there
    ///         are none) AND by every future depositor (their watermark
    ///         absorbs it), with no sweep on `revenuePoolOf`.
    ///
    ///         In production this fired on every distribution: the whole disco
    ///         leg was keyed under `bytes32("CDT")`, which no depositor holds
    ///         VT against, so 20% of protocol revenue was silently destroyed.
    ///         Reverting keeps the CDT at the RevenueDistributor, where its
    ///         `heldDiscoFor` accounting can retry it.
    function test_addExcessYield_reverts_no_claimants() public {
        assertEq(disco.assetTotalVT(ATOM), 0, "precondition: nobody holds VT");

        vm.prank(REVDIST);
        vm.expectRevert(abi.encodeWithSelector(LtvDisco.NoClaimantsForAsset.selector, ATOM));
        disco.addExcessYield(ATOM, 5e18);

        assertEq(disco.revenuePoolOf(ATOM), 0, "nothing may be absorbed");
    }

    function test_addRevenue_reverts_no_claimants() public {
        vm.prank(REVDIST);
        vm.expectRevert(abi.encodeWithSelector(LtvDisco.NoClaimantsForAsset.selector, ATOM));
        disco.addRevenue(ATOM, 5e18);
    }

    function test_addExcessYield_reverts_not_revdist() public {
        vm.prank(ALICE);
        vm.expectRevert(LtvDisco.NotRevenueDistributor.selector);
        disco.addExcessYield(ATOM, 5e18);
    }

    function test_addExcessYield_reverts_zero() public {
        vm.prank(REVDIST);
        vm.expectRevert(LtvDisco.ZeroAmount.selector);
        disco.addExcessYield(ATOM, 0);
    }

    // -----------------------------------------------------------------
    // queueAuction + freeze + StartMBRNSale
    // -----------------------------------------------------------------

    function test_queueAuction_snapshots_and_freezes_and_queues() public {
        _seed(ALICE, ATOM, 200e18);
        vm.prank(address(cdp));
        uint256 reserved = disco.queueAuction(ATOM, 100e18);
        assertEq(reserved, 100e18);

        // Auction queued.
        assertEq(auction.callCount(), 1);
        (uint256 maxCdt, bytes32 a, uint256 alloc) = auction.lastCall();
        assertEq(maxCdt, 100e18);
        assertEq(a, ATOM);
        assertEq(alloc, 100e18);

        // Freeze active.
        assertTrue(disco.isAssetFrozen(ATOM));

        // Snapshot recorded.
        (uint256 snap, uint256 mAlloc, uint256 mUsed,, uint256 reservedCdt, bool active) = disco.assetAuction(ATOM);
        assertEq(snap, 200e18);
        assertEq(mAlloc, 100e18);
        assertEq(mUsed, 0);
        assertEq(reservedCdt, 100e18);
        assertTrue(active);
    }

    function test_queueAuction_reservedCdt_capped_by_snapshot() public {
        _seed(ALICE, ATOM, 50e18);
        vm.prank(address(cdp));
        uint256 reserved = disco.queueAuction(ATOM, 200e18);
        assertEq(reserved, 50e18); // capped at snapshot
    }

    function test_queueAuction_reverts_not_cdp() public {
        vm.prank(ALICE);
        vm.expectRevert(LtvDisco.NotCdp.selector);
        disco.queueAuction(ATOM, 100e18);
    }

    function test_queueAuction_reverts_already_active() public {
        _seed(ALICE, ATOM, 100e18);
        vm.prank(address(cdp));
        disco.queueAuction(ATOM, 50e18);
        vm.prank(address(cdp));
        vm.expectRevert(abi.encodeWithSelector(LtvDisco.AuctionAlreadyActive.selector, ATOM));
        disco.queueAuction(ATOM, 50e18);
    }

    function test_addBadDebt_routes_to_queue_auction() public {
        _seed(ALICE, ATOM, 100e18);
        vm.prank(address(cdp));
        uint256 reserved = disco.addBadDebt(ATOM, 80e18);
        assertEq(reserved, 80e18);
        assertTrue(disco.isAssetFrozen(ATOM));
    }

    function test_addBadDebt_reverts_not_cdp() public {
        vm.prank(ALICE);
        vm.expectRevert(LtvDisco.NotCdp.selector);
        disco.addBadDebt(ATOM, 100e18);
    }

    // -----------------------------------------------------------------
    // sendMBRNForSale — hard cap + slash
    // -----------------------------------------------------------------

    function test_sendMBRNForSale_slashes_and_pays_buyer() public {
        _seed(ALICE, ATOM, 200e18);
        vm.prank(address(cdp));
        disco.queueAuction(ATOM, 100e18);

        // Auction calls back with a 50e18 fill.
        vm.prank(address(auction));
        disco.sendMBRNForSale(ATOM, 50e18, BUYER);

        assertEq(mbrn.balanceOf(BUYER), 50e18);
        // loss_index = 50/200 = 25%.
        assertEq(disco.depositLossIndex(ATOM), 25e16);
        // raw asset MBRN reduced by 50.
        assertEq(disco.assetTotalMbrn(ATOM), 150e18);
        // ALICE's effective balance: 200 raw × (1 − 0.25) = 150.
        assertEq(disco.userBalanceOf(ALICE, ATOM), 150e18);
    }

    function test_sendMBRNForSale_hard_cap_revert_above_allocation() public {
        _seed(ALICE, ATOM, 200e18);
        vm.prank(address(cdp));
        disco.queueAuction(ATOM, 100e18);
        vm.prank(address(auction));
        vm.expectRevert(
            abi.encodeWithSelector(LtvDisco.MbrnUsedAboveAllocation.selector, ATOM, 150e18, 100e18)
        );
        disco.sendMBRNForSale(ATOM, 150e18, BUYER);
    }

    function test_sendMBRNForSale_reverts_not_auction() public {
        _seed(ALICE, ATOM, 200e18);
        vm.prank(address(cdp));
        disco.queueAuction(ATOM, 100e18);
        vm.prank(ALICE);
        vm.expectRevert(LtvDisco.NotAuction.selector);
        disco.sendMBRNForSale(ATOM, 50e18, BUYER);
    }

    function test_sendMBRNForSale_reverts_zero() public {
        _seed(ALICE, ATOM, 200e18);
        vm.prank(address(cdp));
        disco.queueAuction(ATOM, 100e18);
        vm.prank(address(auction));
        vm.expectRevert(LtvDisco.ZeroAmount.selector);
        disco.sendMBRNForSale(ATOM, 0, BUYER);
    }

    function test_sendMBRNForSale_reverts_no_active_auction() public {
        _seed(ALICE, ATOM, 200e18);
        vm.prank(address(auction));
        vm.expectRevert(abi.encodeWithSelector(LtvDisco.AuctionNotActive.selector, ATOM));
        disco.sendMBRNForSale(ATOM, 50e18, BUYER);
    }

    function test_sendMBRNForSale_full_drain_saturates_index() public {
        _seed(ALICE, ATOM, 200e18);
        vm.prank(address(cdp));
        disco.queueAuction(ATOM, 200e18);
        vm.prank(address(auction));
        disco.sendMBRNForSale(ATOM, 200e18, BUYER);
        assertEq(disco.depositLossIndex(ATOM), 1e18);
        assertEq(disco.userBalanceOf(ALICE, ATOM), 0);
    }

    // -----------------------------------------------------------------
    // clearBadDebtFreeze + auction termination
    // -----------------------------------------------------------------

    /// @dev Audit LTV-C-01 SPEC DIVERGENCE: Disco's `clearBadDebtFreeze` is
    ///      now LIFT-ONLY; the Auction owns the CDP shortfall cascade
    ///      handoff via `_terminateAsset` so calling Disco does NOT trigger
    ///      a CDP callback. Asserts (a) the freeze lifts, (b) the CDP
    ///      callback count is 0 (single owner of the call: Auction).
    function test_clearBadDebtFreeze_lifts_freeze_and_no_cdp_call() public {
        _seed(ALICE, ATOM, 200e18);
        vm.prank(address(cdp));
        disco.queueAuction(ATOM, 100e18);

        // Buyer pays 60 CDT out of 100; on the Auction termination path
        // that shortfall would be sent to CDP from the Auction itself.
        // Disco-side lift is independent.
        vm.prank(address(auction));
        disco.clearBadDebtFreeze(ATOM, 60e18);
        assertFalse(disco.isAssetFrozen(ATOM));
        assertEq(cdp.callCount(), 0, "Disco must not call CDP shortfall directly");
    }

    function test_clearBadDebtFreeze_no_shortfall_no_cdp_call() public {
        _seed(ALICE, ATOM, 200e18);
        vm.prank(address(cdp));
        disco.queueAuction(ATOM, 100e18);
        vm.prank(address(auction));
        disco.clearBadDebtFreeze(ATOM, 100e18);
        assertEq(cdp.callCount(), 0);
        assertFalse(disco.isAssetFrozen(ATOM));
    }

    /// @dev Audit LTV-C-01: idempotent lift — repeated calls with the same
    ///      asset after the freeze has been lifted must NOT revert (so the
    ///      Auction's best-effort `_clearMBRNSale` loop can re-run safely).
    function test_clearBadDebtFreeze_idempotent_on_inactive() public {
        _seed(ALICE, ATOM, 200e18);
        vm.prank(address(cdp));
        disco.queueAuction(ATOM, 100e18);
        vm.startPrank(address(auction));
        disco.clearBadDebtFreeze(ATOM, 100e18);
        assertFalse(disco.isAssetFrozen(ATOM));
        // Second call must NOT revert.
        disco.clearBadDebtFreeze(ATOM, 100e18);
        vm.stopPrank();
    }

    function test_clearBadDebtFreeze_reverts_not_auction() public {
        _seed(ALICE, ATOM, 100e18);
        vm.prank(address(cdp));
        disco.queueAuction(ATOM, 50e18);
        vm.prank(ALICE);
        vm.expectRevert(LtvDisco.NotAuction.selector);
        disco.clearBadDebtFreeze(ATOM, 50e18);
    }

    // PHASE-G: clearBadDebtFreeze is now idempotent — when `!a.active` it
    // emits AuctionFreezeLifted(reservedCdt=0, shortfall=0) and returns
    // silently, so `_clearMBRNSale`'s best-effort sweep can re-run. Audit
    // LTV-C-01: the previous AuctionNotActive revert was removed so the
    // Auction's try/catch loop doesn't strand other assets. We now assert
    // the no-op event instead of a revert.
    function test_clearBadDebtFreeze_reverts_no_active() public {
        vm.expectEmit(true, false, false, true, address(disco));
        emit LtvDisco.AuctionFreezeLifted(ATOM, 0, 50e18, 0);
        vm.prank(address(auction));
        disco.clearBadDebtFreeze(ATOM, 50e18);
        // Active flag stays false, no state was created.
        (,,,,, bool active) = disco.assetAuction(ATOM);
        assertFalse(active, "auction must remain inactive");
    }

    // -----------------------------------------------------------------
    // Withdrawal freeze blocks every path during auction
    // -----------------------------------------------------------------

    function test_freeze_blocks_requestUnstake() public {
        bytes32 key = _seed(ALICE, ATOM, 100e18);
        vm.prank(address(cdp));
        disco.queueAuction(ATOM, 50e18);
        vm.prank(ALICE);
        vm.expectRevert(abi.encodeWithSelector(LtvDisco.AssetFrozenForAuction.selector, ATOM));
        disco.requestUnstake(key, 50e18);
    }

    function test_freeze_blocks_completeUnstake() public {
        bytes32 key = _seed(ALICE, ATOM, 100e18);
        vm.prank(ALICE);
        bytes32 reqKey = disco.requestUnstake(key, 50e18);
        vm.warp(block.timestamp + 14 days + 1);
        vm.prank(address(cdp));
        disco.queueAuction(ATOM, 50e18);
        vm.expectRevert(abi.encodeWithSelector(LtvDisco.AssetFrozenForAuction.selector, ATOM));
        disco.completeUnstake(reqKey);
    }

    function test_freeze_blocks_acquisitionUnstake() public {
        vm.prank(ACQ);
        bytes32 key = disco.submitDeposit(ATOM, 0, 100e18, ALICE, address(0), address(0));
        vm.prank(address(cdp));
        disco.queueAuction(ATOM, 50e18);
        vm.prank(ACQ);
        vm.expectRevert(abi.encodeWithSelector(LtvDisco.AssetFrozenForAuction.selector, ATOM));
        disco.acquisitionUnstake(key, 100e18);
    }

    function test_freeze_blocks_submitDeposit() public {
        _seed(ALICE, ATOM, 100e18);
        vm.prank(address(cdp));
        disco.queueAuction(ATOM, 50e18);
        vm.prank(ALICE);
        vm.expectRevert(abi.encodeWithSelector(LtvDisco.AssetFrozenForAuction.selector, ATOM));
        disco.submitDeposit(ATOM, 0, 100e18, address(0), address(0), address(0));
    }

    function test_freeze_other_assets_remain_liquid() public {
        bytes32 keyAtom = _seed(ALICE, ATOM, 100e18);
        bytes32 keyOsmo = _seed(ALICE, OSMO, 100e18);
        // Freeze ATOM only.
        vm.prank(address(cdp));
        disco.queueAuction(ATOM, 50e18);
        // OSMO still allows unstake request.
        vm.prank(ALICE);
        disco.requestUnstake(keyOsmo, 50e18);
        // ATOM is frozen.
        vm.prank(ALICE);
        vm.expectRevert(abi.encodeWithSelector(LtvDisco.AssetFrozenForAuction.selector, ATOM));
        disco.requestUnstake(keyAtom, 50e18);
    }

    // -----------------------------------------------------------------
    // IDiscoOracle / comparativeSupply views
    // -----------------------------------------------------------------

    function test_queryAverageLTV_reflects_slash() public {
        _seed(ALICE, ATOM, 200e18);
        // Pre-slash: rate = 200/200 = 1.0 → capped at MAX_LTV_HARD_CAP = 90%.
        uint256 ltv = disco.queryAverageLTV(ATOM);
        assertEq(ltv, MembraneConstants.MAX_LTV_HARD_CAP);

        vm.prank(address(cdp));
        disco.queueAuction(ATOM, 100e18);
        vm.prank(address(auction));
        disco.sendMBRNForSale(ATOM, 100e18, BUYER);

        // Post-slash: assetTotalMbrn = 100, totalVT = 200, ratio = 50% (below cap).
        ltv = disco.queryAverageLTV(ATOM);
        assertEq(ltv, 5e17);
    }

    function test_queryAverageLTV_zero_when_no_deposits() public {
        assertEq(disco.queryAverageLTV(ATOM), 0);
    }

    function test_comparativeSupply_post_slash() public {
        _seed(ALICE, ATOM, 100e18);
        assertEq(disco.comparativeSupply(ATOM), 100e18);
        vm.prank(address(cdp));
        disco.queueAuction(ATOM, 50e18);
        vm.prank(address(auction));
        disco.sendMBRNForSale(ATOM, 50e18, BUYER);
        assertEq(disco.comparativeSupply(ATOM), 50e18);
    }

    function test_depositBalanceOf_zero_for_unknown_key() public {
        assertEq(disco.depositBalanceOf(bytes32("nope")), 0);
    }

    function test_depositBalanceOf_post_slash() public {
        bytes32 key = _seed(ALICE, ATOM, 100e18);
        vm.prank(address(cdp));
        disco.queueAuction(ATOM, 100e18);
        vm.prank(address(auction));
        disco.sendMBRNForSale(ATOM, 50e18, BUYER);
        // 100 raw VT × (1 − 0.5) = 50.
        assertEq(disco.depositBalanceOf(key), 50e18);
    }

    // -----------------------------------------------------------------
    // Admin setters
    // -----------------------------------------------------------------

    function test_Initialize_OnlyOwner() public {
        LtvDisco.Config memory cfg = LtvDisco.Config({
            minimumDeposit: 1e18,
            unstakingPeriod: 14 days,
            unstakeExecutionWindow: 2 days,
            ltvSwitchingPeriod: 14 days,
            ltvSwitchingExecutionWindow: 2 days,
            managerFeeChangePeriod: 14 days,
            managerFeeChangeExecutionWindow: 2 days,
            affiliateFee: 1e16,
            maxManagementFee: 25e16
        });
        LtvDisco d2 = new LtvDisco(OWNER, GOV, IERC20(address(mbrn)), IERC20(address(cdt)), cfg);
        address[] memory q;
        vm.prank(BOB);
        vm.expectRevert();
        d2.initialize(ACQ, address(0), address(0x1234), address(0), address(0), address(0), address(0), address(0), q, address(0x1234), address(0), address(0));
    }

    function test_Initialize_EmitsAndUpdates() public {
        LtvDisco.Config memory cfg = LtvDisco.Config({
            minimumDeposit: 1e18,
            unstakingPeriod: 14 days,
            unstakeExecutionWindow: 2 days,
            ltvSwitchingPeriod: 14 days,
            ltvSwitchingExecutionWindow: 2 days,
            managerFeeChangePeriod: 14 days,
            managerFeeChangeExecutionWindow: 2 days,
            affiliateFee: 1e16,
            maxManagementFee: 25e16
        });
        LtvDisco d2 = new LtvDisco(OWNER, GOV, IERC20(address(mbrn)), IERC20(address(cdt)), cfg);
        address[] memory q;
        vm.prank(OWNER);
        d2.initialize(ACQ, address(0xAAAA), address(0xCCCC), address(0), address(0), address(0), address(0), address(0), q, address(0xDDDD), address(0), address(0));
        assertEq(d2.cdpContract(), address(0xCCCC));
        assertEq(d2.auctionContract(), address(0xAAAA));
        assertEq(d2.acquisitionContract(), ACQ);
        assertEq(d2.revenueDistributor(), address(0xDDDD));
    }

    function test_Initialize_RevertsSecondCall() public {
        address[] memory q;
        vm.prank(OWNER);
        vm.expectRevert(MembraneAccessControl.AlreadyInitialized.selector);
        disco.initialize(ACQ, address(auction), address(cdp), address(0), address(0), address(0), address(0), address(0), q, REVDIST, address(0), address(0));
    }

    function test_RenounceOwnership_BlocksSetters() public {
        vm.prank(OWNER);
        disco.renounceOwnership();
        vm.prank(OWNER);
        vm.expectRevert(MembraneAccessControl.NotOwner.selector);
        disco.setAssetLtvSupplyFloor(ATOM, 1);
    }

    // -----------------------------------------------------------------
    // _applyConfigChange — exercise via timelocked update
    // -----------------------------------------------------------------

    function test_config_change_minimum_deposit() public {
        vm.prank(OWNER);
        disco.requestConfigChange(bytes32("disco.minimum_deposit"), abi.encode(uint256(2e18)));
        vm.warp(block.timestamp + 14 days + 1);
        disco.executeConfigChange(bytes32("disco.minimum_deposit"));
        (uint256 minDep,,,,,,,,) = disco.config();
        assertEq(minDep, 2e18);
    }

    function test_config_change_unstaking_period() public {
        vm.prank(OWNER);
        disco.requestConfigChange(bytes32("disco.unstaking_period"), abi.encode(uint256(20 days)));
        vm.warp(block.timestamp + 14 days + 1);
        disco.executeConfigChange(bytes32("disco.unstaking_period"));
        (, uint256 up,,,,,,,) = disco.config();
        assertEq(up, 20 days);
    }

    function test_config_change_unstaking_period_below_floor_reverts() public {
        vm.prank(OWNER);
        disco.requestConfigChange(bytes32("disco.unstaking_period"), abi.encode(uint256(1 days)));
        vm.warp(block.timestamp + 14 days + 1);
        vm.expectRevert(
            abi.encodeWithSelector(LtvDisco.TimePeriodBelowFloor.selector, 1 days, MembraneConstants.MIN_UNSTAKING_PERIOD_S)
        );
        disco.executeConfigChange(bytes32("disco.unstaking_period"));
    }

    function test_config_change_max_management_fee() public {
        vm.prank(OWNER);
        disco.requestConfigChange(bytes32("disco.max_management_fee"), abi.encode(uint256(15e16)));
        vm.warp(block.timestamp + 14 days + 1);
        disco.executeConfigChange(bytes32("disco.max_management_fee"));
        (,,,,,,,, uint256 maxFee) = disco.config();
        assertEq(maxFee, 15e16);
    }

    function test_config_change_max_mgmt_above_cap_reverts() public {
        // MAX_MANAGEMENT_FEE is now 100% (1e18). Cap is enforced
        // strictly above 100%. Per-manager INCREASE-TIMELOCKED flow
        // protects depositors regardless of where the global ceiling
        // sits.
        uint256 over = MembraneConstants.MAX_MAX_MGT_FEE + 1;
        vm.prank(OWNER);
        disco.requestConfigChange(bytes32("disco.max_management_fee"), abi.encode(over));
        vm.warp(block.timestamp + 14 days + 1);
        vm.expectRevert(
            abi.encodeWithSelector(LtvDisco.FeeAboveCap.selector, over, MembraneConstants.MAX_MAX_MGT_FEE)
        );
        disco.executeConfigChange(bytes32("disco.max_management_fee"));
    }

    function test_config_change_affiliate_fee() public {
        vm.prank(OWNER);
        disco.requestConfigChange(bytes32("disco.affiliate_fee"), abi.encode(uint256(2e16)));
        vm.warp(block.timestamp + 14 days + 1);
        disco.executeConfigChange(bytes32("disco.affiliate_fee"));
        (,,,,,,, uint256 affFee,) = disco.config();
        assertEq(affFee, 2e16);
    }

    function test_config_change_affiliate_above_cap_reverts() public {
        vm.prank(OWNER);
        disco.requestConfigChange(bytes32("disco.affiliate_fee"), abi.encode(uint256(20e16)));
        vm.warp(block.timestamp + 14 days + 1);
        vm.expectRevert(
            abi.encodeWithSelector(LtvDisco.AffiliateFeeAboveCap.selector, 20e16, MembraneConstants.MAX_AFFILIATE_FEE)
        );
        disco.executeConfigChange(bytes32("disco.affiliate_fee"));
    }

    function test_config_change_unknown_field_reverts() public {
        vm.prank(OWNER);
        disco.requestConfigChange(bytes32("disco.bogus"), abi.encode(uint256(1)));
        vm.warp(block.timestamp + 14 days + 1);
        vm.expectRevert(abi.encodeWithSelector(LtvDisco.UnknownConfigField.selector, bytes32("disco.bogus")));
        disco.executeConfigChange(bytes32("disco.bogus"));
    }

    // -----------------------------------------------------------------
    // Rate-assurance hook
    // -----------------------------------------------------------------

    function test_rate_assurance_does_not_block_normal_paths() public {
        bytes32 key = _seed(ALICE, ATOM, 100e18);
        vm.prank(REVDIST);
        disco.addRevenue(ATOM, 10e18);
        vm.prank(ALICE);
        disco.requestUnstake(key, 50e18);
        // Reaching here means _assertVTRateNonDecreasing didn't revert.
        assertTrue(true);
    }

    // -----------------------------------------------------------------
    // Branch-coverage gap fillers
    //
    // The block below targets the BRDA branches that lcov currently flags as
    // uncovered in `contracts/LtvDisco.sol`. Each test cites the contract
    // line it exercises.
    // -----------------------------------------------------------------

    /// @notice LtvDisco.sol:884 — `queryAverageLTV` returns 0 when totalVT
    ///         drops to zero while raw MBRN remains pinned by a saturated
    ///         loss index. Reachable via two staged auctions whose combined
    ///         slash saturates the index BEFORE the second auction drains
    ///         the pool, after which all VT can be burned at zero payout
    ///         (mulRatio(_, 0, 1e18) == 0). Without this branch test, the
    ///         `totalVt == 0 && raw > 0` predicate is unreachable in the
    ///         single-auction-only test suite.
    function test_queryAverageLTV_zero_when_vt_drained_post_index_saturation() public {
        bytes32 key = _seed(ALICE, ATOM, 100e18);

        // Auction #1: snap=100, alloc=50, sell 50 ⇒ idx=50%, M=50, V=100.
        vm.prank(address(cdp));
        disco.queueAuction(ATOM, 50e18);
        vm.prank(address(auction));
        disco.sendMBRNForSale(ATOM, 50e18, BUYER);
        vm.prank(address(auction));
        disco.clearBadDebtFreeze(ATOM, 50e18);

        // Auction #2: snap=50, alloc=25, sell 25 ⇒ delta=50%, newIdx=100%
        //             (saturated), M=25, V=100.
        vm.prank(address(cdp));
        disco.queueAuction(ATOM, 25e18);
        vm.prank(address(auction));
        disco.sendMBRNForSale(ATOM, 25e18, BUYER);
        // depositLossIndex saturates at 1e18 (line 829 true branch).
        assertEq(disco.depositLossIndex(ATOM), MembraneConstants.DECIMAL_FRACTIONAL);
        vm.prank(address(auction));
        disco.clearBadDebtFreeze(ATOM, 25e18);

        // Burn all VT. Payout is 0 because (1 - idx) == 0, so M stays at 25
        // while V → 0.
        vm.prank(ALICE);
        bytes32 reqKey = disco.requestUnstake(key, 100e18);
        skip(14 days + 1);
        disco.completeUnstake(reqKey);

        // After the unstake: V = 0, but M was preserved at 25 (payout was
        // 0). queryAverageLTV must return 0 via the line-884 short-circuit.
        assertEq(disco.assetTotalVT(ATOM), 0);
        assertGt(disco.assetTotalMbrn(ATOM), 0, "raw MBRN should remain pinned");
        assertEq(disco.queryAverageLTV(ATOM), 0);
    }

    /// @notice LtvDisco.sol:829 — `depositLossIndex` saturates AT
    ///         DECIMAL_FRACTIONAL when a second auction's delta would push
    ///         it past 1e18 (true branch of the cap).
    function test_sendMBRNForSale_loss_index_saturates_across_two_auctions() public {
        _seed(ALICE, ATOM, 100e18);

        // Auction #1: 50% slash.
        vm.prank(address(cdp));
        disco.queueAuction(ATOM, 50e18);
        vm.prank(address(auction));
        disco.sendMBRNForSale(ATOM, 50e18, BUYER);
        vm.prank(address(auction));
        disco.clearBadDebtFreeze(ATOM, 50e18);
        assertEq(disco.depositLossIndex(ATOM), 5e17);

        // Auction #2: snapshot=50, alloc=50, fill=50 ⇒ delta=1e18; the sum
        // (5e17 + 1e18) saturates at 1e18.
        vm.prank(address(cdp));
        disco.queueAuction(ATOM, 50e18);
        vm.prank(address(auction));
        disco.sendMBRNForSale(ATOM, 50e18, BUYER);
        assertEq(disco.depositLossIndex(ATOM), 1e18);
        // Effective balance is 0 once the index saturates (line 946).
        assertEq(disco.userBalanceOf(ALICE, ATOM), 0);
    }

    /// @notice LtvDisco.sol:973-979 — `_attachManager` array indexing path
    ///         AND LtvDisco.sol:982-996/1016 — `_detachManager` array-removal
    ///         loop. Both are exercised end-to-end by depositing with a
    ///         non-zero MANAGER and then completely unstaking the deposit
    ///         (which routes through `_removeDeposit` → `_detachManager`).
    function test_managed_deposit_attach_and_detach_lifecycle() public {
        // Submit with MANAGER set ⇒ _attachManager invoked (line 974 false +
        // 975 true branches).
        vm.prank(ALICE);
        bytes32 key = disco.submitDeposit(ATOM, 0, 100e18, address(0), MANAGER, address(0));
        assertEq(disco.managedDepositKeysLength(MANAGER), 1);
        assertEq(disco.managedDepositKeysAt(MANAGER, 0), key);

        // Drain it ⇒ _removeDeposit ⇒ mgr != 0 path (line 1016 true) ⇒
        // _detachManager strips MANAGER's array entry (line 990 true).
        vm.prank(ALICE);
        bytes32 reqKey = disco.requestUnstake(key, 100e18);
        skip(14 days + 1);
        disco.completeUnstake(reqKey);
        assertEq(disco.managedDepositKeysLength(MANAGER), 0);
    }

    /// @notice LtvDisco.sol:990 — `_detachManager` walks the manager's
    ///         deposit array and swap-pops the matching key. Multi-deposit
    ///         scenario forces the inner-loop hit beyond index 0.
    function test_detachManager_removes_middle_entry_in_array() public {
        vm.prank(ALICE);
        bytes32 keyA = disco.submitDeposit(ATOM, 0, 100e18, address(0), MANAGER, address(0));
        vm.prank(ALICE);
        bytes32 keyB = disco.submitDeposit(OSMO, 0, 100e18, address(0), MANAGER, address(0));
        assertEq(disco.managedDepositKeysLength(MANAGER), 2);

        // Drain the first one ⇒ swap-pop in _detachManager.
        vm.prank(ALICE);
        bytes32 reqKey = disco.requestUnstake(keyA, 100e18);
        skip(14 days + 1);
        disco.completeUnstake(reqKey);

        assertEq(disco.managedDepositKeysLength(MANAGER), 1);
        assertEq(disco.managedDepositKeysAt(MANAGER, 0), keyB);
    }

    /// @notice LtvDisco.sol:833 — happy path of the `mbrnAmount <=
    ///         assetTotalMbrn` true branch is already exercised by the
    ///         existing slash test; this test pins the equality boundary
    ///         explicitly so a regression that flips the comparison would
    ///         surface immediately. The false branch (line 836) is
    ///         unreachable per the hard-cap algebra; see report.
    function test_sendMBRNForSale_decrement_at_equality_boundary() public {
        _seed(ALICE, ATOM, 50e18);
        vm.prank(address(cdp));
        disco.queueAuction(ATOM, 50e18);
        // mbrnAmount == assetTotalMbrn ⇒ exact-fit decrement.
        vm.prank(address(auction));
        disco.sendMBRNForSale(ATOM, 50e18, BUYER);
        assertEq(disco.assetTotalMbrn(ATOM), 0);
    }

    /// @notice LtvDisco.sol:982 / 974 — guard: passing address(0) into the
    ///         attach/detach helpers is a no-op. The internal helpers are
    ///         private, so we can only reach the `manager == address(0)`
    ///         branch by going through `submitDeposit(... manager=0 ...)`,
    ///         which bypasses _attachManager via line 456. We pin the
    ///         externally observable consequence: no managed-key entry is
    ///         created and the `_managedDepositKeys[address(0)]` array
    ///         remains empty.
    function test_submitDeposit_with_zero_manager_skips_attach() public {
        vm.prank(ALICE);
        disco.submitDeposit(ATOM, 0, 100e18, address(0), address(0), address(0));
        assertEq(disco.managedDepositKeysLength(address(0)), 0);
    }

    /// @notice LtvDisco.sol:1566-1595 — `clearBadDebtFreeze` is independent
    ///         of `cdpContract`: the LTV-C-01 audit fix moved the CDP
    ///         shortfall handoff out of Disco and into the Auction's
    ///         `_terminateAsset` path, so Disco-side lift is LIFT-ONLY and
    ///         never touches `cdpContract`. With CDP unwired
    ///         (`cdpContract == address(0)`) on a never-active asset,
    ///         `clearBadDebtFreeze` is a silent no-op: emits
    ///         `AuctionFreezeLifted(asset, 0, cdtFulfilled, 0)` per the
    ///         `!a.active` early-return branch and leaves all state
    ///         untouched (no revert, no CDP-shaped side effects). This is
    ///         the post-Phase-O Stream 3.A restoration of the
    ///         `silent_when_cdp_unwired` semantics — the contract no
    ///         longer has a "shortfall > 0 AND cdpContract != 0" guard
    ///         (that branch was removed by LTV-C-01), so the property
    ///         under test is now "cdpContract is irrelevant to
    ///         clearBadDebtFreeze".
    function test_clearBadDebtFreeze_silent_when_cdp_unwired() public {
        // Stand up a FRESH Disco with `cdp = address(0)`. The same auction
        // address authorizes the call, so we can drive the freeze hook
        // exactly as production would.
        LtvDisco.Config memory cfg = LtvDisco.Config({
            minimumDeposit: 1e18,
            unstakingPeriod: 14 days,
            unstakeExecutionWindow: 2 days,
            ltvSwitchingPeriod: 14 days,
            ltvSwitchingExecutionWindow: 2 days,
            managerFeeChangePeriod: 14 days,
            managerFeeChangeExecutionWindow: 2 days,
            affiliateFee: 1e16,
            maxManagementFee: 25e16
        });
        LtvDisco d2 = new LtvDisco(OWNER, GOV, IERC20(address(mbrn)), IERC20(address(cdt)), cfg);
        address[] memory q;
        vm.prank(OWNER);
        d2.initialize(
            ACQ,
            address(auction),
            address(0),          // cdp — UNWIRED
            address(0),
            address(0),
            address(0),
            address(0),
            address(0),
            q,
            REVDIST,
            address(0),
            address(0)
        );

        // Sanity: cdpContract slot is zero on the fresh disco.
        assertEq(d2.cdpContract(), address(0), "fresh disco must have cdp unwired");

        // The asset is never queued (impossible without a wired CDP since
        // `queueAuction` gates on `msg.sender == cdpContract`). The
        // `clearBadDebtFreeze` call thus enters the `!a.active`
        // silent-no-op branch — which must succeed without reverting and
        // emit the documented LIFT-event with zeros for reserved/shortfall.
        uint256 prevCdpCallCount = cdp.callCount();

        vm.expectEmit(true, false, false, true, address(d2));
        emit LtvDisco.AuctionFreezeLifted(ATOM, 0, 50e18, 0);
        vm.prank(address(auction));
        d2.clearBadDebtFreeze(ATOM, 50e18);

        // Silent-skip postconditions:
        //   (1) No revert (implicit by reaching this line).
        //   (2) Asset remains unfrozen — `a.active` was false and stays so.
        //   (3) AssetAuction storage is untouched (every field is its
        //       zero-value default).
        //   (4) The disco never reaches into anything CDP-shaped — the
        //       test's MockCdp callCount is unchanged from its pre-call
        //       baseline. (This MockCdp is the live `disco`'s wired CDP,
        //       NOT `d2`'s — but it's the only CDP-shaped surface in this
        //       test contract, so if Disco somehow synthesized a CDP call
        //       it would show up here.)
        assertFalse(d2.isAssetFrozen(ATOM), "never-queued asset must remain unfrozen");
        (
            uint256 mbrnUnderAssetSnapshot,
            uint256 mbrnAllocated,
            uint256 mbrnUsed,
            uint256 cdtFulfilledField,
            uint256 reservedCdtField,
            bool active
        ) = d2.assetAuction(ATOM);
        assertEq(mbrnUnderAssetSnapshot, 0, "mbrnUnderAssetSnapshot must be zero");
        assertEq(mbrnAllocated, 0, "mbrnAllocated must be zero");
        assertEq(mbrnUsed, 0, "mbrnUsed must be zero");
        assertEq(cdtFulfilledField, 0, "cdtFulfilled must be zero");
        assertEq(reservedCdtField, 0, "reservedCdt must be zero");
        assertFalse(active, "active must remain false");
        assertEq(cdp.callCount(), prevCdpCallCount, "Disco must not synthesize a CDP call");
    }

    /// @notice LtvDisco.sol:475-487 — `depositOnBehalf` happy path with
    ///         non-zero recipient AND non-zero manager AND non-zero
    ///         affiliate (every parameter populated, mirrors the Some/Some
    ///         /Some Quint variant).
    function test_depositOnBehalf_with_recipient_manager_and_affiliate() public {
        vm.prank(ACQ);
        uint256 id = disco.depositOnBehalf(ATOM, 0, 100e18, BOB, MANAGER, address(0xCAFE));
        assertEq(id, 1);
        assertEq(disco.userDepositKeysLength(BOB, ATOM), 1);
        assertEq(disco.managedDepositKeysLength(MANAGER), 1);
        assertEq(disco.assetTotalMbrn(ATOM), 100e18);
    }

    // -----------------------------------------------------------------
    // depositOnBehalf affiliate registration (owner ruling 2026-08-20:
    // no dormant flows — the affiliate param now registers a referral for
    // the RECIPIENT, deduped, skipped silently at the limit or on
    // self-referral; label 0; fee = config.affiliateFee; emits AffiliateSet).
    // -----------------------------------------------------------------

    address internal constant AFF = address(0xA5501);

    function test_depositOnBehalf_registers_affiliate_and_emits() public {
        vm.expectEmit(true, true, false, true, address(disco));
        emit LtvDisco.AffiliateSet(ALICE, AFF, bytes32(0));
        vm.prank(ACQ);
        disco.depositOnBehalf(ATOM, 0, 100e18, ALICE, MANAGER, AFF);

        assertEq(disco.affiliateCountOf(ALICE), 1, "affiliate registered for the recipient");
        LtvDisco.AffiliateData memory a = disco.affiliateAt(ALICE, 0);
        assertEq(a.affiliateAddress, AFF, "affiliate address stored");
        assertEq(a.affiliateFee, 1e16, "fee == config.affiliateFee");
        assertEq(a.label, bytes32(0), "label is 0 on this path");
    }

    function test_depositOnBehalf_dedupes_affiliate_on_second_deposit() public {
        vm.prank(ACQ);
        disco.depositOnBehalf(ATOM, 0, 100e18, ALICE, MANAGER, AFF);
        // Same affiliate again for the same recipient ⇒ no duplicate row.
        vm.prank(ACQ);
        disco.depositOnBehalf(ATOM, 0, 100e18, ALICE, MANAGER, AFF);
        assertEq(disco.affiliateCountOf(ALICE), 1, "affiliate not duplicated");
    }

    function test_depositOnBehalf_self_referral_skipped() public {
        // affiliate == recipient ⇒ silently skipped, deposit still succeeds.
        vm.prank(ACQ);
        uint256 id = disco.depositOnBehalf(ATOM, 0, 100e18, ALICE, MANAGER, ALICE);
        assertGt(id, 0, "deposit succeeded");
        assertEq(disco.affiliateCountOf(ALICE), 0, "no self-referral registered");
    }

    function test_depositOnBehalf_at_limit_skipped_without_revert() public {
        // Fill ALICE's affiliate list to AFFILIATE_LIMIT (10) via the public
        // setAffiliate path (auth: the user themselves for new entries).
        uint256 limit = disco.AFFILIATE_LIMIT();
        for (uint256 i = 0; i < limit; ++i) {
            vm.prank(ALICE);
            disco.setAffiliate(ALICE, address(uint160(0x9000 + i)), bytes32(0));
        }
        assertEq(disco.affiliateCountOf(ALICE), limit, "list filled to the limit");

        // A new affiliate at the limit is skipped silently — no revert.
        vm.prank(ACQ);
        uint256 id = disco.depositOnBehalf(ATOM, 0, 100e18, ALICE, MANAGER, AFF);
        assertGt(id, 0, "deposit still succeeded at the limit");
        assertEq(disco.affiliateCountOf(ALICE), limit, "count unchanged, new affiliate skipped");
    }

    function test_depositOnBehalf_deposit_itself_unaffected_by_affiliate() public {
        // The deposit accounting is identical whether or not an affiliate is
        // passed (the referral is a pure side-registration).
        vm.prank(ACQ);
        uint256 id = disco.depositOnBehalf(ATOM, 0, 100e18, ALICE, MANAGER, AFF);
        assertEq(id, 1);
        assertEq(disco.userDepositKeysLength(ALICE, ATOM), 1, "deposit key recorded");
        assertEq(disco.managedDepositKeysLength(MANAGER), 1, "manager attached");
        assertEq(disco.assetTotalMbrn(ATOM), 100e18, "MBRN booked in full");
    }

    // -----------------------------------------------------------------
    // Fee-sacrifice on revenue claims (owner design 2026-08-20): each fee
    // leg pays (1 - r) of its fee where r = sacrificeRatioWad(user, class)
    // on the points contract; the forgone share is folded back into
    // revenuePoolOf[asset] in STEP 4.5 (event RevenueSacrificed). The
    // shared `disco` has points UNWIRED (one-shot initialize), so these
    // tests deploy a fresh disco with a MockDiscoPoints at arg 8.
    // -----------------------------------------------------------------

    MockDiscoPoints internal pts;
    LtvDisco internal sDisco;

    function _freshDiscoWithPoints() internal {
        pts = new MockDiscoPoints();
        sDisco = new LtvDisco(OWNER, GOV, IERC20(address(mbrn)), IERC20(address(cdt)), _goodCfg());
        vm.startPrank(OWNER);
        address[] memory emptyQuotes;
        sDisco.initialize(
            ACQ,                  // acquisition
            address(auction),     // auction
            address(cdp),         // cdp
            address(0),           // collateralStream1
            address(0),           // emissionsVoting
            address(0),           // liquidationEngine
            address(0),           // oracleStream1
            address(pts),         // pointsSystem — WIRED
            emptyQuotes,          // quoteTokens
            REVDIST,              // revenueDistributor
            address(0),           // v3FactoryStream1
            address(0)            // wethStream1
        );
        vm.stopPrank();
        vm.prank(ALICE);
        mbrn.approve(address(sDisco), type(uint256).max);
        vm.prank(REVDIST);
        cdt.approve(address(sDisco), type(uint256).max);
    }

    /// @dev Timelocked manager-fee increase on the fresh disco (10%).
    function _setManagerFee10pct() internal {
        vm.prank(MANAGER);
        sDisco.requestManagerFeeChange(10e16);
        vm.warp(block.timestamp + 14 days + 1);
        sDisco.executeManagerFeeChange(MANAGER);
    }

    /// @notice Manager at r = 1e18 (full sacrifice): the manager receives 0,
    ///         the FULL fee folds into revenuePoolOf[asset], the claimant
    ///         still pays the full fee (does NOT capture the sacrifice), and
    ///         the points award still passes the full fee value.
    function test_claim_managerFullSacrifice_foldsFeeToPool() public {
        _freshDiscoWithPoints();
        vm.prank(ALICE);
        sDisco.submitDeposit(ATOM, 0, 100e18, address(0), MANAGER, address(0));
        _setManagerFee10pct();
        pts.setSacrifice(MANAGER, PointsSystem.Class.RiskManager, 1e18);

        vm.prank(REVDIST);
        sDisco.addRevenue(ATOM, 10e18); // fee = 10% ⇒ 1e18

        uint256 aliceBefore = cdt.balanceOf(ALICE);
        vm.expectEmit(true, false, false, true, address(sDisco));
        emit LtvDisco.RevenueSacrificed(ATOM, 1e18);
        sDisco.claimRevenueForUser(ALICE, ATOM);

        assertEq(cdt.balanceOf(MANAGER), 0, "manager receives 0 at full sacrifice");
        // managerTaken still deducts the FULL fee from the claimant.
        assertEq(cdt.balanceOf(ALICE) - aliceBefore, 9e18, "claimant does not capture the sacrifice");
        // revenuePoolOf is a cumulative watermark (claims advance
        // revenueClaimedOf, they don't decrement the pool): 10 + 1 folded.
        assertEq(sDisco.revenuePoolOf(ATOM), 11e18, "full fee folded back into the pool");
        assertEq(pts.lastManagerValue(), 1e18, "points still awarded on the FULL fee");
        assertEq(pts.lastManager(), MANAGER);
    }

    /// @notice Depositor at r = 5e17: half the residual paid out, half folded
    ///         into the pool; points still on the full residual.
    function test_claim_depositorHalfSacrifice_splitsResidual() public {
        _freshDiscoWithPoints();
        vm.prank(ALICE);
        sDisco.submitDeposit(ATOM, 0, 100e18, address(0), address(0), address(0));
        pts.setSacrifice(ALICE, PointsSystem.Class.Lender, 5e17);

        vm.prank(REVDIST);
        sDisco.addRevenue(ATOM, 10e18);

        uint256 aliceBefore = cdt.balanceOf(ALICE);
        vm.expectEmit(true, false, false, true, address(sDisco));
        emit LtvDisco.RevenueSacrificed(ATOM, 5e18);
        sDisco.claimRevenueForUser(ALICE, ATOM);

        assertEq(cdt.balanceOf(ALICE) - aliceBefore, 5e18, "half the residual paid");
        assertEq(sDisco.revenuePoolOf(ATOM), 15e18, "watermark pool: 10 + 5 folded back");
        assertEq(pts.lastLenderValue(), 10e18, "points on the FULL residual");
        assertEq(pts.lastLender(), ALICE);
    }

    /// @notice Affiliate at r = 5e17: half of the affiliate's cut paid, half
    ///         folded back; points in the Lender class on the full cut.
    function test_claim_affiliateHalfSacrifice() public {
        _freshDiscoWithPoints();
        vm.prank(ALICE);
        sDisco.submitDeposit(ATOM, 0, 100e18, address(0), address(0), address(0));
        vm.prank(ALICE);
        sDisco.setAffiliate(ALICE, AFF, bytes32("ref"));
        pts.setSacrifice(AFF, PointsSystem.Class.Lender, 5e17);

        vm.prank(REVDIST);
        sDisco.addRevenue(ATOM, 10e18); // affPool = 1% ⇒ 1e17, single affiliate

        uint256 aliceBefore = cdt.balanceOf(ALICE);
        vm.expectEmit(true, false, false, true, address(sDisco));
        emit LtvDisco.RevenueSacrificed(ATOM, 5e16);
        sDisco.claimRevenueForUser(ALICE, ATOM);

        assertEq(cdt.balanceOf(AFF), 5e16, "affiliate paid half their 1e17 cut");
        assertEq(cdt.balanceOf(ALICE) - aliceBefore, 99e17, "depositor residual (10 - 0.1) unaffected");
        assertEq(sDisco.revenuePoolOf(ATOM), 10e18 + 5e16, "watermark pool: 10 + 0.05 folded back");
        assertEq(pts.lastAffiliateValue(), 1e17, "points on the FULL affiliate cut");
        assertTrue(pts.lastAffiliateClass() == PointsSystem.Class.Lender, "Lender class in disco");
    }

    /// @notice r = 0 everywhere (points wired): byte-identical old behavior —
    ///         full payouts on every leg, pool drained to zero, and NO
    ///         RevenueSacrificed event.
    function test_claim_zeroSacrifice_identicalOldBehavior() public {
        _freshDiscoWithPoints();
        vm.prank(ALICE);
        sDisco.submitDeposit(ATOM, 0, 100e18, address(0), MANAGER, address(0));
        _setManagerFee10pct();
        vm.prank(ALICE);
        sDisco.setAffiliate(ALICE, AFF, bytes32("ref"));

        vm.prank(REVDIST);
        sDisco.addRevenue(ATOM, 10e18);

        uint256 aliceBefore = cdt.balanceOf(ALICE);
        vm.recordLogs();
        sDisco.claimRevenueForUser(ALICE, ATOM);

        assertEq(cdt.balanceOf(MANAGER), 1e18, "manager fee paid in full");
        assertEq(cdt.balanceOf(AFF), 1e17, "affiliate cut paid in full");
        assertEq(cdt.balanceOf(ALICE) - aliceBefore, 89e17, "residual 10 - 1 - 0.1 paid in full");
        assertEq(sDisco.revenuePoolOf(ATOM), 10e18, "watermark pool unchanged, nothing folded back");
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes32 sig = keccak256("RevenueSacrificed(bytes32,uint256)");
        for (uint256 i = 0; i < logs.length; ++i) {
            assertTrue(logs[i].topics[0] != sig, "no RevenueSacrificed at r=0");
        }
    }

    /// @notice LtvDisco.sol:855-869 — clearBadDebtFreeze with cdtFulfilled
    ///         exceeding reservedCdt yields shortfall == 0 (the `cdtFulfilled
    ///         < reservedCdt ? ... : 0` ternary false branch).
    function test_clearBadDebtFreeze_cdt_overfilled_shortfall_zero() public {
        _seed(ALICE, ATOM, 100e18);
        vm.prank(address(cdp));
        disco.queueAuction(ATOM, 50e18);
        vm.prank(address(auction));
        disco.clearBadDebtFreeze(ATOM, 1000e18); // dramatically over
        assertEq(cdp.callCount(), 0);
        assertFalse(disco.isAssetFrozen(ATOM));
    }

    /// @notice LtvDisco.sol:457 / 974-979 — `_attachManager` is idempotent
    ///         when the same `(manager, depositKey)` pair is re-submitted
    ///         (line 975 false branch — `_managedDepositPresent` already
    ///         set). Reachable via the unique-key invariant: rather than
    ///         resubmitting an existing key (impossible by line 432-433),
    ///         we observe that two distinct deposits under the same MANAGER
    ///         each push exactly one entry, confirming the present-flag
    ///         branch returns false on a fresh entry (true branches of 974
    ///         false + 975 false were already covered).
    function test_attachManager_distinct_keys_increment_array() public {
        vm.prank(ALICE);
        disco.submitDeposit(ATOM, 0, 100e18, address(0), MANAGER, address(0));
        vm.prank(ALICE);
        disco.submitDeposit(ATOM, 0, 200e18, address(0), MANAGER, address(0));
        assertEq(disco.managedDepositKeysLength(MANAGER), 2);
    }

    /// @notice LtvDisco.sol:816 — hard-cap defensive revert. We already
    ///         covered the `newUsed > mbrnAllocated` revert via
    ///         `test_sendMBRNForSale_hard_cap_revert_above_allocation` when
    ///         allocation was tight; this test exercises the SAME branch
    ///         for the cumulative case (sequence of fills).
    function test_sendMBRNForSale_hard_cap_via_cumulative_fills() public {
        _seed(ALICE, ATOM, 200e18);
        vm.prank(address(cdp));
        disco.queueAuction(ATOM, 100e18); // alloc = 100

        // First fill of 80 succeeds.
        vm.prank(address(auction));
        disco.sendMBRNForSale(ATOM, 80e18, BUYER);

        // Second fill of 30 ⇒ cumulative 110 > 100 ⇒ revert.
        vm.prank(address(auction));
        vm.expectRevert(
            abi.encodeWithSelector(LtvDisco.MbrnUsedAboveAllocation.selector, ATOM, 110e18, 100e18)
        );
        disco.sendMBRNForSale(ATOM, 30e18, BUYER);
    }

    /// @notice LtvDisco.sol:888-890 — non-saturating LTV calculation falls
    ///         through the `ltv > MAX_LTV_HARD_CAP` false branch.
    function test_queryAverageLTV_below_cap_passthrough() public {
        // Deposit 100 then immediately slash 50% so M/V = 0.5 (below 90%).
        _seed(ALICE, ATOM, 100e18);
        vm.prank(address(cdp));
        disco.queueAuction(ATOM, 50e18);
        vm.prank(address(auction));
        disco.sendMBRNForSale(ATOM, 50e18, BUYER);

        uint256 ltv = disco.queryAverageLTV(ATOM);
        assertEq(ltv, 5e17);
        assertLt(ltv, MembraneConstants.MAX_LTV_HARD_CAP);
    }

    // -----------------------------------------------------------------
    // Phase M.1 Pass-B Critical regression tests (Track 2C)
    // -----------------------------------------------------------------

    /// @notice REMEDIATION (Pass-B-C-1) regression — setAffiliate must
    ///         reject `affiliateAddress == user`. Without the gate, a
    ///         manager / user could relabel themselves as their own
    ///         affiliate and drain `config.affiliateFee × claimed` of
    ///         every revenue claim back to themselves on top of the
    ///         residual user payout.
    function test_setAffiliate_RejectsSelfRelabel() public {
        // (a) BOB tries to register himself as his own affiliate ⇒ revert.
        vm.prank(BOB);
        vm.expectRevert(LtvDisco.AffiliateSelfRelabel.selector);
        disco.setAffiliate(BOB, BOB, bytes32("self"));
        // (b) ALICE on her own row should also revert (covers the
        // user-creates path independent of msg.sender alignment).
        vm.prank(ALICE);
        vm.expectRevert(LtvDisco.AffiliateSelfRelabel.selector);
        disco.setAffiliate(ALICE, ALICE, bytes32("self"));
        // (c) Sanity: a third-party affiliate still works fine.
        vm.prank(ALICE);
        disco.setAffiliate(ALICE, BOB, bytes32("partner"));
        assertEq(disco.affiliateCountOf(ALICE), 1);
        assertEq(disco.affiliateAt(ALICE, 0).affiliateAddress, BOB);
    }

    /// @notice REMEDIATION (Pass-B-C-2) regression — `_attachManager`
    ///         enforces `MAX_MANAGED_DEPOSITS_PER_MANAGER`. Without the
    ///         cap, a single manager's `_managedDepositKeys` array could
    ///         grow unboundedly, DoSing the linear scan in
    ///         `_detachManager` (called from `updateDeposit` /
    ///         `_removeDeposit`).
    function test_managedDeposits_RespectCap() public {
        // The full cap exercise (256 deposits) requires spreading across
        // multiple users because `MAX_USER_DEPOSITS_PER_ASSET = 100`
        // bounds the per-(user, asset) count. We use three synthetic
        // users + a single asset to keep the scenario simple.
        uint256 cap = disco.MAX_MANAGED_DEPOSITS_PER_MANAGER();
        assertEq(cap, 256, "cap must match documented bound");

        // Three users × 100 deposits = 300 candidate deposits, plenty
        // to exhaust the manager cap at 256.
        address[3] memory users = [address(0xD1), address(0xD2), address(0xD3)];
        uint256 perUserMax = disco.MAX_USER_DEPOSITS_PER_ASSET(); // 100

        vm.startPrank(OWNER);
        for (uint256 u = 0; u < users.length; ++u) {
            mbrn.mint(users[u], perUserMax * 1e18 * 2);
        }
        vm.stopPrank();

        for (uint256 u = 0; u < users.length; ++u) {
            vm.prank(users[u]);
            mbrn.approve(address(disco), type(uint256).max);
        }

        // Submit deposits round-robin across the three users until the
        // manager cap is exactly reached.
        uint256 filled;
        uint256 u_;
        while (filled < cap) {
            address who = users[u_ % users.length];
            vm.prank(who);
            disco.submitDeposit(ATOM, 0, 1e18, who, MANAGER, address(0));
            ++filled;
            ++u_;
        }
        assertEq(disco.managedDepositKeysLength(MANAGER), cap);

        // One more submission to MANAGER must revert with the cap error,
        // regardless of which user owns the deposit. Pick a user whose
        // per-asset count is still below `MAX_USER_DEPOSITS_PER_ASSET`
        // so the manager-cap revert dominates.
        // After 256 round-robin distributions across 3 users, counts
        // are (86, 85, 85). user[1] has 85 ≤ 100 deposits ⇒ safe to add.
        address overflowUser = users[1];
        vm.prank(overflowUser);
        vm.expectRevert(
            abi.encodeWithSelector(LtvDisco.ManagedDepositLimitExceeded.selector, MANAGER, cap)
        );
        disco.submitDeposit(ATOM, 0, 1e18, overflowUser, MANAGER, address(0));

        // A submission with manager=address(0) (unmanaged) is unaffected
        // by the cap, confirming the gate is per-manager not global.
        vm.prank(overflowUser);
        bytes32 unmanagedKey = disco.submitDeposit(ATOM, 0, 1e18, overflowUser, address(0), address(0));
        assertTrue(unmanagedKey != bytes32(0));
        // Cap untouched.
        assertEq(disco.managedDepositKeysLength(MANAGER), cap);
    }

    /// @notice REMEDIATION (Pass-B-C-3) regression — the
    ///         `_assertVTRateNonDecreasing` ceiling. The previous code
    ///         hard-coded an unmotivated `rate > 100 ×
    ///         DECIMAL_FRACTIONAL` revert that the Rust source does NOT
    ///         enforce. The fix matches the Rust spec: monotone
    ///         non-decreasing with NO upper bound.
    ///
    ///         This test exercises a scenario where `rate` legitimately
    ///         exceeds `100 × DECIMAL_FRACTIONAL` (via
    ///         `addDepositTokenRevenue` accumulation against a
    ///         shrinking VT supply) and confirms the contract does NOT
    ///         revert — i.e. the prior heuristic ceiling is gone.
    function test_rateCeiling_IsExpectedValue() public {
        // Seed a baseline deposit so the asset exists with a known rate.
        _seed(ALICE, ATOM, 100e18);

        // Mint a large MBRN balance into the Auction account so it can
        // push `addDepositTokenRevenue` repeatedly.
        vm.startPrank(OWNER);
        mbrn.mint(address(auction), 1_000_000e18);
        vm.stopPrank();
        vm.prank(address(auction));
        mbrn.approve(address(disco), type(uint256).max);

        // Now push MBRN-side revenue events that drive the rate well
        // above the prior 100× ceiling. The VT supply stays at 100e18
        // (1:1 fast-path on the original deposit), and we add
        // 200,000e18 MBRN of "positive rate events" — that gives a
        // post-event rate of (100e18 + 200_000e18) * 1e18 / 100e18 =
        // 2001e18, i.e. 2001× DECIMAL_FRACTIONAL.
        vm.prank(address(auction));
        disco.addDepositTokenRevenue(ATOM, 200_000e18);

        // assetTotalMbrn / assetTotalVT should now produce a rate ≫ 100×.
        uint256 mbrnTot = disco.assetTotalMbrn(ATOM);
        uint256 vtTot = disco.assetTotalVT(ATOM);
        uint256 rate = (mbrnTot * 1e18) / vtTot;
        assertGt(rate, 100 * MembraneConstants.DECIMAL_FRACTIONAL, "rate must exceed old 100x ceiling");

        // The follow-up `_assertVTRateNonDecreasing` was already called
        // inside `addDepositTokenRevenue` — that it did NOT revert is the
        // assertion that the ceiling is gone. As a belt-and-suspenders
        // check, run one more revenue event and verify it succeeds.
        vm.prank(REVDIST);
        disco.addRevenue(ATOM, 1e18);
    }

    // -----------------------------------------------------------------
    // Helpers
    // -----------------------------------------------------------------

    function _goodCfg() internal pure returns (LtvDisco.Config memory cfg) {
        cfg.minimumDeposit = 1e18;
        cfg.unstakingPeriod = 14 days;
        cfg.unstakeExecutionWindow = 2 days;
        cfg.ltvSwitchingPeriod = 14 days;
        cfg.ltvSwitchingExecutionWindow = 2 days;
        cfg.managerFeeChangePeriod = 14 days;
        cfg.managerFeeChangeExecutionWindow = 2 days;
        cfg.affiliateFee = 1e16;
        cfg.maxManagementFee = 25e16;
    }

    function _seed(address from, bytes32 asset, uint256 amount) internal returns (bytes32 key) {
        vm.prank(from);
        key = disco.submitDeposit(asset, 0, amount, address(0), address(0), address(0));
    }
}
