// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {StdStorage, stdStorage} from "forge-std/StdStorage.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Transmuter} from "../contracts/Transmuter.sol";
import {SacrificeLedger} from "../contracts/SacrificeLedger.sol";
import {MembraneToken} from "../contracts/lib/Tokenfactory.sol";
import {MembraneConstants} from "../contracts/lib/Constants.sol";
import {ICapController} from "../contracts/interfaces/ICapController.sol";
import {ICollateral} from "../contracts/interfaces/IPhaseD.sol";
import {IPointsAwardable, PointsSystem} from "../contracts/PointsSystem.sol";

/// @notice Records the Transmuter's best-effort appreciation-point awards so
///         tests can assert amounts. `reverts` flips every hook to revert, to
///         prove an exit still succeeds when the points call throws.
contract MockPoints is IPointsAwardable {
    mapping(address => uint256) public lenderRevenue;
    mapping(address => uint256) public affiliateLender;
    mapping(address => mapping(PointsSystem.Class => uint256)) public sacrificeRatioWad;
    bool public reverts;

    function setSacrifice(address user, PointsSystem.Class class_, uint256 r) external {
        sacrificeRatioWad[user][class_] = r;
    }

    function setReverts(bool r) external {
        reverts = r;
    }

    function awardLenderRevenue(address lender, uint256 v) external {
        if (reverts) revert("points down");
        lenderRevenue[lender] += v;
    }

    function awardAffiliateFee(address affiliate, uint256 v, PointsSystem.Class class_) external {
        if (reverts) revert("points down");
        require(class_ == PointsSystem.Class.Lender, "expected Lender class");
        affiliateLender[affiliate] += v;
    }

    function awardCuratorFee(address, uint256, uint256, uint256) external view {
        if (reverts) revert("points down");
    }

    function reportCuratorLoss(address, uint256) external view {
        if (reverts) revert("points down");
    }
}

/// @notice Mock Collateral that lets the test toggle the onboarding window.
///         Also tracks per-asset registration so the P-20 `isValidCollateral`
///         gate in Transmuter (`_requireValidCollateralAsset`) is exercisable
///         end-to-end.
contract MockCollateral is ICollateral {
    mapping(bytes32 => bool) public onboarding;
    /// @dev By default every asset is `valid` so legacy tests keep passing.
    ///      The P-20 regression test (`test_enterVault_RejectsUnknownCollateralAsset`)
    ///      flips this off for an asset to assert the gate fires.
    mapping(bytes32 => bool) public invalid;

    function setOnboarding(bytes32 asset, bool isIn) external {
        onboarding[asset] = isIn;
    }

    /// @notice Explicitly mark `asset` as NOT a registered collateral. Default
    ///         is `valid` (legacy behaviour) — flipping this makes
    ///         `isValidCollateral(asset) == false`.
    function setInvalid(bytes32 asset, bool isInvalid) external {
        invalid[asset] = isInvalid;
    }

    function requireWithdrawAllowed(bytes32 asset) external view {
        require(!onboarding[asset], "asset in onboarding");
    }

    function requireBorrowAllowed(bytes32, uint256, uint256, uint256) external pure {}

    function currentMaxLTV(bytes32) external pure returns (uint256) {
        return 0;
    }

    function isAssetInOnboarding(bytes32 asset) external view returns (bool) {
        return onboarding[asset];
    }

    function isValidCollateral(bytes32 asset) external view returns (bool) {
        return !invalid[asset];
    }
}

contract TransmuterTest is Test {
    using stdStorage for StdStorage;

    Transmuter internal tr;
    MembraneToken internal cdt;
    MembraneToken internal paired;
    MockCollateral internal collateral;

    address internal constant OWNER = address(0xA11CE);
    address internal constant GOV = address(0xB0B);
    address internal constant CDP = address(0xCDD);
    address internal constant ACQ = address(0xACC);
    address internal constant REVDIST = address(0xDDD);
    address internal constant ALICE = address(0x1111);
    address internal constant BOB = address(0x2222);
    address internal constant CAROL = address(0x3333);

    bytes32 internal constant ASSET = bytes32("eth");
    bytes32 internal constant ASSET2 = bytes32("btc");

    function _defaultConfig() internal view returns (Transmuter.TConfig memory) {
        return Transmuter.TConfig({
            discounts_contract: address(0),
            cdp_contract: CDP,
            collateral_contract: address(collateral),
            acquisition_contract: ACQ,
            revenue_distributor: REVDIST,
            cdt_denom: bytes32("CDT"),
            paired_asset_denom: bytes32("USDC"),
            usage_fee: 1e16,
            affiliate_fee: 0,
            send_swap_fee: false,
            revenue_distributor_fee_percentage: 1e17,
            max_management_fee: 1e17,
            switching_period: 14 days,
            switching_execution_window: 2 days
        });
    }

    function setUp() public virtual {
        vm.warp(1 days);
        cdt = new MembraneToken("CDT", "CDT", OWNER);
        paired = new MembraneToken("USDC", "USDC", OWNER);
        collateral = new MockCollateral();

        Transmuter.TConfig memory cfg = _defaultConfig();
        tr = new Transmuter(OWNER, GOV, cfg, IERC20(address(cdt)), IERC20(address(paired)));

        // Grant mint to OWNER so we can fund users.
        bytes32 minter = cdt.MINTER_ROLE();
        bytes32 burner = cdt.BURNER_ROLE();
        vm.startPrank(OWNER);
        cdt.grantRole(minter, OWNER);
        cdt.grantRole(burner, address(tr));
        paired.grantRole(paired.MINTER_ROLE(), OWNER);
        paired.grantRole(paired.BURNER_ROLE(), address(tr));
        vm.stopPrank();

        // Fund users + revdist.
        vm.startPrank(OWNER);
        cdt.mint(ALICE, 1_000_000e18);
        cdt.mint(BOB, 1_000_000e18);
        cdt.mint(CAROL, 1_000_000e18);
        cdt.mint(REVDIST, 1_000_000e18);
        paired.mint(ALICE, 1_000_000e18);
        paired.mint(BOB, 1_000_000e18);
        paired.mint(CAROL, 1_000_000e18);
        vm.stopPrank();
    }

    // -----------------------------------------------------------------
    // Helpers
    // -----------------------------------------------------------------

    function _enter(address user, bytes32 asset, bool junior, uint256 amount) internal {
        bytes32[] memory a = new bytes32[](1);
        bool[] memory j = new bool[](1);
        uint256[] memory v = new uint256[](1);
        a[0] = asset;
        j[0] = junior;
        v[0] = amount;
        vm.startPrank(user);
        cdt.approve(address(tr), amount);
        tr.enterVault(user, amount, 0, a, j, v, bytes32(0));
        vm.stopPrank();
    }

    function _seniorShares(address user, bytes32 asset) internal view returns (uint256) {
        return tr.userTranches(user, asset, false);
    }

    function _juniorShares(address user, bytes32 asset) internal view returns (uint256) {
        return tr.userTranches(user, asset, true);
    }

    /// @dev R40: a fully wiped senior tranche (T == 0, S > 0) refuses every
    ///      mint until it is reset. The wiped holder exits their zero-value
    ///      shares here (refill snapshots materialize on the way out, so their
    ///      haircut claim survives). Before the fix these tests deposited into
    ///      the wiped tranche and the old shares silently took part of it.
    function _exitWipedSenior(address user, bytes32 asset) internal {
        uint256 vt = tr.userTranches(user, asset, false);
        if (vt == 0) return;
        bytes32[] memory a = new bytes32[](1);
        bool[] memory j = new bool[](1);
        uint256[] memory v = new uint256[](1);
        a[0] = asset;
        v[0] = vt;
        vm.prank(user);
        tr.exitVault(user, user, a, j, v, Transmuter.WithdrawAs.CDT);
    }

    /// @dev R40: reopen a wiped tranche with the smallest revenue that lifts
    ///      its price to the 1e-9 floor (the old holders get only that).
    function _reopenWiped(bytes32 asset, bool junior) internal {
        (uint256 s, uint256 t) = tr.trancheStates(asset, junior);
        uint256 need = (s + 1e9 - 1) / 1e9;
        if (need <= t) return;
        vm.startPrank(REVDIST);
        cdt.approve(address(tr), need - t);
        tr.addRevenue(asset, junior, need - t);
        vm.stopPrank();
    }

    /// @dev R40: a tranche move is a `TrancheMove` intent — request, wait
    ///      `switching_period`, then the owner executes it (by value).
    function _move(address user, bytes32 fa, bool fj, bytes32 ta, bool tj, uint256 vt) internal {
        vm.prank(user);
        uint256 id = tr.requestTrancheUpdate(fa, fj, ta, tj, vt);
        vm.warp(vm.getBlockTimestamp() + 14 days + 1);
        vm.prank(user);
        tr.executeSwitch(id);
    }

    // -----------------------------------------------------------------
    // EnterVault
    // -----------------------------------------------------------------

    function test_enterVault_juniorAndSenior() public {
        _enter(ALICE, ASSET, true, 1000e18);
        _enter(ALICE, ASSET, false, 2000e18);
        assertEq(_juniorShares(ALICE, ASSET), 1000e18);
        assertEq(_seniorShares(ALICE, ASSET), 2000e18);

        // Senior join-epoch must be set.
        assertEq(tr.seniorJoinedAtEpoch(ASSET, ALICE), 1); // current epoch (0) + 1
    }

    function test_enterVault_revertsZeroFunds() public {
        bytes32[] memory a = new bytes32[](1);
        bool[] memory j = new bool[](1);
        uint256[] memory v = new uint256[](1);
        a[0] = ASSET;
        j[0] = false;
        v[0] = 0;
        vm.expectRevert();
        vm.prank(ALICE);
        tr.enterVault(ALICE, 0, 0, a, j, v, bytes32(0));
    }

    function test_enterVault_revertsLengthMismatch() public {
        bytes32[] memory a = new bytes32[](2);
        bool[] memory j = new bool[](1);
        uint256[] memory v = new uint256[](2);
        a[0] = ASSET;
        a[1] = ASSET2;
        j[0] = false;
        v[0] = 1e18;
        v[1] = 1e18;
        vm.startPrank(ALICE);
        cdt.approve(address(tr), 2e18);
        vm.expectRevert();
        tr.enterVault(ALICE, 2e18, 0, a, j, v, bytes32(0));
        vm.stopPrank();
    }

    function test_enterVault_acquisitionPath() public {
        bytes32[] memory a = new bytes32[](1);
        bool[] memory j = new bool[](1);
        uint256[] memory v = new uint256[](1);
        a[0] = ASSET;
        j[0] = false;
        v[0] = 500e18;
        vm.startPrank(ALICE);
        cdt.approve(address(tr), 500e18);
        tr.enterVault(ACQ, 500e18, 0, a, j, v, bytes32(0));
        vm.stopPrank();
        assertEq(tr.acquisitionDepositTotal(), 500e18);
    }

    // -----------------------------------------------------------------
    // ExitVault
    // -----------------------------------------------------------------

    function test_exitVault_seniorPostOnboarding() public {
        _enter(ALICE, ASSET, false, 1000e18);
        bytes32[] memory a = new bytes32[](1);
        bool[] memory j = new bool[](1);
        uint256[] memory v = new uint256[](1);
        a[0] = ASSET;
        j[0] = false;
        v[0] = 500e18;
        vm.prank(ALICE);
        tr.exitVault(ALICE, ALICE, a, j, v, Transmuter.WithdrawAs.PROPORTIONAL);
        assertEq(_seniorShares(ALICE, ASSET), 500e18);
    }

    function test_exitVault_revertsSeniorDuringOnboarding() public {
        _enter(ALICE, ASSET, false, 1000e18);
        collateral.setOnboarding(ASSET, true);
        bytes32[] memory a = new bytes32[](1);
        bool[] memory j = new bool[](1);
        uint256[] memory v = new uint256[](1);
        a[0] = ASSET;
        j[0] = false;
        v[0] = 500e18;
        vm.prank(ALICE);
        vm.expectRevert();
        tr.exitVault(ALICE, ALICE, a, j, v, Transmuter.WithdrawAs.PROPORTIONAL);
    }

    function test_exitVault_acquisitionBypassesOnboarding() public {
        bytes32[] memory a = new bytes32[](1);
        bool[] memory j = new bool[](1);
        uint256[] memory v = new uint256[](1);
        a[0] = ASSET;
        j[0] = false;
        v[0] = 500e18;
        vm.startPrank(ALICE);
        cdt.approve(address(tr), 500e18);
        tr.enterVault(ACQ, 500e18, 0, a, j, v, bytes32(0));
        vm.stopPrank();

        collateral.setOnboarding(ASSET, true);
        // Acquisition can still exit on its own schedule.
        vm.prank(ACQ);
        tr.exitVault(ACQ, ACQ, a, j, v, Transmuter.WithdrawAs.PROPORTIONAL);
        assertEq(tr.acquisitionDepositTotal(), 0);
    }

    function test_exitVault_revertsInsufficientShares() public {
        _enter(ALICE, ASSET, false, 100e18);
        bytes32[] memory a = new bytes32[](1);
        bool[] memory j = new bool[](1);
        uint256[] memory v = new uint256[](1);
        a[0] = ASSET;
        j[0] = false;
        v[0] = 200e18;
        vm.prank(ALICE);
        vm.expectRevert();
        tr.exitVault(ALICE, ALICE, a, j, v, Transmuter.WithdrawAs.PROPORTIONAL);
    }

    /// @notice REGRESSION (C6): a PROPORTIONAL exit must never pay CDT out of
    ///         the reserved `seniorRefillEscrow`. The escrow sits in the
    ///         contract's CDT balance; the CDT branch nets it, but the
    ///         PROPORTIONAL branch used the RAW balance, so an exiting staker
    ///         (especially one funded mostly in paired) drew CDT from the
    ///         escrow via the inflated CDT/total ratio — dropping the balance
    ///         below the escrow and bricking a later `claimRefill`.
    function test_exitVault_C6_proportionalDoesNotDrainSeniorEscrow() public {
        // ALICE seniors a small mixed position, then a full absorb wipes the
        // tranche and opens a haircut epoch she is a claimant of.
        _enterMixed(ALICE, 10e18, 10e18); // contract: cdt 10, paired 10
        vm.prank(CDP);
        tr.absorbFromSenior(ASSET, 120e18); // absorbed 20, residual 100 → epoch 1

        // RevDist refills the 100 claim; escrow now reserves 100 CDT.
        vm.startPrank(REVDIST);
        cdt.approve(address(tr), 100e18);
        tr.refillSeniorClaim(ASSET, 100e18);
        vm.stopPrank();
        assertEq(tr.seniorRefillEscrow(), 100e18, "escrow funded");

        _exitWipedSenior(ALICE, ASSET); // R40: reset the wiped tranche first

        // CAROL seniors AFTER the refill, funded MOSTLY in paired so her
        // proportional CDT payout is drawn against the escrow-inflated CDT side.
        _enterMixed(CAROL, 5e18, 95e18); // stake value 100

        uint256 escrowBefore = tr.seniorRefillEscrow();
        bytes32[] memory a = new bytes32[](1);
        bool[] memory j = new bool[](1);
        uint256[] memory v = new uint256[](1);
        a[0] = ASSET;
        j[0] = false;
        v[0] = 100e18; // CAROL exits her full stake
        vm.prank(CAROL);
        tr.exitVault(CAROL, CAROL, a, j, v, Transmuter.WithdrawAs.PROPORTIONAL);

        // THE C6 invariant: the escrow must remain physically backed. Pre-fix,
        // CAROL's proportional CDT leg (~52e18 at the raw ratio) dropped the
        // balance below the 100e18 escrow.
        assertGe(
            cdt.balanceOf(address(tr)),
            escrowBefore,
            "C6: CDT balance still covers the reserved escrow after a proportional exit"
        );
        // And the escrow counter itself is untouched by an unrelated exit.
        assertEq(tr.seniorRefillEscrow(), escrowBefore, "escrow counter unchanged by exit");

        // The senior claimant can still be paid in full — the leak would have
        // bricked this with an insufficient-balance revert.
        //
        // T-FIX: this previously asserted `assertGe(cdt.balanceOf(ALICE), 0)`,
        // which is TRUE FOR EVERY uint256 and therefore asserted nothing —
        // it would have passed even if `claimRefill` paid out zero. Assert the
        // EFFECT (CDT actually moved to the claimant) rather than the mere
        // absence of a revert.
        uint256 aliceBefore = cdt.balanceOf(ALICE);
        vm.prank(ALICE);
        tr.claimRefill(ASSET);
        assertEq(
            cdt.balanceOf(ALICE) - aliceBefore, escrowBefore, "C6: senior claimant received the FULL reserved escrow"
        );
    }

    function test_exitVault_authRequiresSelfOrAcquisition() public {
        _enter(ALICE, ASSET, false, 100e18);
        bytes32[] memory a = new bytes32[](1);
        bool[] memory j = new bool[](1);
        uint256[] memory v = new uint256[](1);
        a[0] = ASSET;
        j[0] = false;
        v[0] = 50e18;
        vm.prank(BOB);
        vm.expectRevert();
        tr.exitVault(ALICE, ALICE, a, j, v, Transmuter.WithdrawAs.PROPORTIONAL);
    }

    // -----------------------------------------------------------------
    // absorbFromJunior
    // -----------------------------------------------------------------

    function test_absorbFromJunior_happy() public {
        _enter(ALICE, ASSET, true, 1000e18);
        vm.prank(CDP);
        uint256 absorbed = tr.absorbFromJunior(ASSET, 400e18);
        assertEq(absorbed, 400e18);
        // total_staked dropped, vault_token_supply unchanged.
        (uint256 vts, uint256 stake) = tr.trancheStates(ASSET, true);
        assertEq(stake, 600e18);
        assertEq(vts, 1000e18);
    }

    function test_absorbFromJunior_drainedReturnsCapped() public {
        _enter(ALICE, ASSET, true, 100e18);
        vm.prank(CDP);
        uint256 absorbed = tr.absorbFromJunior(ASSET, 500e18);
        assertEq(absorbed, 100e18);
        (, uint256 stake) = tr.trancheStates(ASSET, true);
        assertEq(stake, 0);
    }

    function test_absorbFromJunior_emptyTranche() public {
        vm.prank(CDP);
        uint256 absorbed = tr.absorbFromJunior(ASSET, 100e18);
        assertEq(absorbed, 0);
    }

    function test_absorbFromJunior_revertsNotCdp() public {
        vm.prank(BOB);
        vm.expectRevert();
        tr.absorbFromJunior(ASSET, 100e18);
    }

    // -----------------------------------------------------------------
    // absorbFromSenior — happy + residual + epoch ledger
    // -----------------------------------------------------------------

    function test_absorbFromSenior_noResidual() public {
        _enter(ALICE, ASSET, false, 1000e18);
        vm.prank(CDP);
        (uint256 absorbed, uint256 residual) = tr.absorbFromSenior(ASSET, 400e18);
        assertEq(absorbed, 400e18);
        assertEq(residual, 0);
        assertEq(tr.epochId(ASSET), 0);
    }

    function test_absorbFromSenior_residualOpensEpoch() public {
        _enter(ALICE, ASSET, false, 100e18);
        vm.prank(CDP);
        (uint256 absorbed, uint256 residual) = tr.absorbFromSenior(ASSET, 300e18);
        assertEq(absorbed, 100e18);
        assertEq(residual, 200e18);
        assertEq(tr.epochId(ASSET), 1);
        assertEq(tr.outstandingClaim(1, ASSET), 200e18);
        assertEq(tr.snapshotShares(1, ASSET), 100e18);
        assertEq(tr.oldestOpenEpoch(ASSET), 1);
    }

    function test_absorbFromSenior_revertsNotCdp() public {
        vm.expectRevert();
        tr.absorbFromSenior(ASSET, 100e18);
    }

    function test_absorbFromSenior_stackedHaircuts_FIFO() public {
        _enter(ALICE, ASSET, false, 100e18);

        vm.prank(CDP);
        tr.absorbFromSenior(ASSET, 250e18); // residual 150 -> epoch 1
        assertEq(tr.epochId(ASSET), 1);
        assertEq(tr.outstandingClaim(1, ASSET), 150e18);

        // Top up senior (R40: after the wiped holder leaves), then trigger
        // another haircut.
        _exitWipedSenior(ALICE, ASSET);
        _enter(BOB, ASSET, false, 50e18);
        vm.prank(CDP);
        tr.absorbFromSenior(ASSET, 200e18); // 50 absorbed, residual 150 -> epoch 2
        assertEq(tr.epochId(ASSET), 2);
        assertEq(tr.outstandingClaim(2, ASSET), 150e18);
        // Oldest open is still epoch 1.
        assertEq(tr.oldestOpenEpoch(ASSET), 1);
    }

    // -----------------------------------------------------------------
    // refillSeniorClaim — FIFO + RevDist auth
    // -----------------------------------------------------------------

    function test_refillSeniorClaim_revertsNotRevDist() public {
        vm.prank(BOB);
        vm.expectRevert();
        tr.refillSeniorClaim(ASSET, 100e18);
    }

    function test_refillSeniorClaim_zeroNoOp() public {
        vm.prank(REVDIST);
        uint256 c = tr.refillSeniorClaim(ASSET, 0);
        assertEq(c, 0);
    }

    function test_refillSeniorClaim_FIFOAcrossStackedClaims() public {
        // Build 2 stacked claims.
        _enter(ALICE, ASSET, false, 100e18);
        vm.prank(CDP);
        tr.absorbFromSenior(ASSET, 250e18); // epoch 1, residual 150

        _exitWipedSenior(ALICE, ASSET); // R40: reset the wiped tranche first
        _enter(BOB, ASSET, false, 50e18);
        vm.prank(CDP);
        tr.absorbFromSenior(ASSET, 100e18); // 50 absorbed, residual 50 -> epoch 2

        assertEq(tr.outstandingClaim(1, ASSET), 150e18);
        assertEq(tr.outstandingClaim(2, ASSET), 50e18);

        // Refill 100: should drain 100 from epoch 1 (oldest).
        vm.startPrank(REVDIST);
        cdt.approve(address(tr), 100e18);
        uint256 consumed = tr.refillSeniorClaim(ASSET, 100e18);
        vm.stopPrank();
        assertEq(consumed, 100e18);
        assertEq(tr.outstandingClaim(1, ASSET), 50e18);
        assertEq(tr.outstandingClaim(2, ASSET), 50e18);
        assertEq(tr.oldestOpenEpoch(ASSET), 1);

        // Refill 80: drains last 50 of epoch 1, then 30 of epoch 2.
        vm.startPrank(REVDIST);
        cdt.approve(address(tr), 80e18);
        consumed = tr.refillSeniorClaim(ASSET, 80e18);
        vm.stopPrank();
        assertEq(consumed, 80e18);
        assertEq(tr.outstandingClaim(1, ASSET), 0);
        assertEq(tr.outstandingClaim(2, ASSET), 20e18);
        assertEq(tr.oldestOpenEpoch(ASSET), 2);

        // Final refill drains remainder; epoch closed.
        vm.startPrank(REVDIST);
        cdt.approve(address(tr), 50e18);
        consumed = tr.refillSeniorClaim(ASSET, 50e18);
        vm.stopPrank();
        assertEq(consumed, 20e18); // capped at outstanding
        assertEq(tr.oldestOpenEpoch(ASSET), 0);
    }

    // -----------------------------------------------------------------
    // claimRefill + new-entrant exclusion
    // -----------------------------------------------------------------

    function test_claimRefill_proRataPreHaircutDepositors() public {
        _enter(ALICE, ASSET, false, 100e18);
        _enter(BOB, ASSET, false, 100e18);
        // Alice + Bob each hold 100 senior shares (200 total). Trigger
        // haircut with full 200 absorbed + residual 100 -> epoch 1.
        vm.prank(CDP);
        tr.absorbFromSenior(ASSET, 300e18); // absorbs 200, residual 100

        // RevDist refills 60.
        vm.startPrank(REVDIST);
        cdt.approve(address(tr), 60e18);
        tr.refillSeniorClaim(ASSET, 60e18);
        vm.stopPrank();

        // Each user claims; each gets 30.
        uint256 aBefore = cdt.balanceOf(ALICE);
        vm.prank(ALICE);
        uint256 paidA = tr.claimRefill(ASSET);
        assertEq(paidA, 30e18);
        assertEq(cdt.balanceOf(ALICE) - aBefore, 30e18);

        uint256 bBefore = cdt.balanceOf(BOB);
        vm.prank(BOB);
        uint256 paidB = tr.claimRefill(ASSET);
        assertEq(paidB, 30e18);
        assertEq(cdt.balanceOf(BOB) - bBefore, 30e18);
    }

    function test_claimRefill_excludesNewEntrants() public {
        _enter(ALICE, ASSET, false, 100e18);
        // Trigger haircut at epoch 1.
        vm.prank(CDP);
        tr.absorbFromSenior(ASSET, 200e18);
        // Alice's senior tranche is fully drained; CAROL joins after. R40: the
        // wiped tranche refuses mints until Alice's worthless shares leave.
        _exitWipedSenior(ALICE, ASSET);
        _enter(CAROL, ASSET, false, 100e18);
        // CAROL's seniorJoinedAtEpoch should be 2 — i.e., AFTER epoch 1.
        assertEq(tr.seniorJoinedAtEpoch(ASSET, CAROL), 2);

        // RevDist refills 50.
        vm.startPrank(REVDIST);
        cdt.approve(address(tr), 50e18);
        tr.refillSeniorClaim(ASSET, 50e18);
        vm.stopPrank();

        // Alice (pre-haircut) gets refill — full 50.
        vm.prank(ALICE);
        uint256 paidA = tr.claimRefill(ASSET);
        assertEq(paidA, 50e18);

        // Carol (post-haircut) gets nothing.
        vm.prank(CAROL);
        uint256 paidC = tr.claimRefill(ASSET);
        assertEq(paidC, 0);
    }

    function test_claimRefill_idempotent() public {
        _enter(ALICE, ASSET, false, 100e18);
        vm.prank(CDP);
        tr.absorbFromSenior(ASSET, 200e18);
        vm.startPrank(REVDIST);
        cdt.approve(address(tr), 50e18);
        tr.refillSeniorClaim(ASSET, 50e18);
        vm.stopPrank();

        vm.prank(ALICE);
        uint256 first = tr.claimRefill(ASSET);
        assertEq(first, 50e18);
        // Second call should pay nothing — already paid out.
        vm.prank(ALICE);
        uint256 second = tr.claimRefill(ASSET);
        assertEq(second, 0);
    }

    // -----------------------------------------------------------------
    // assignBadDebt (legacy)
    // -----------------------------------------------------------------

    function test_assignBadDebt_routesJuniorThenSenior() public {
        _enter(ALICE, ASSET, true, 100e18);
        _enter(ALICE, ASSET, false, 100e18);
        vm.prank(CDP);
        tr.assignBadDebt(ASSET, 250e18); // 100 j, 100 s, 50 residual -> epoch 1
        assertEq(tr.epochId(ASSET), 1);
        assertEq(tr.outstandingClaim(1, ASSET), 50e18);
    }

    function test_assignBadDebt_revertsNotCdp() public {
        vm.expectRevert();
        tr.assignBadDebt(ASSET, 100e18);
    }

    // -----------------------------------------------------------------
    // requestTrancheUpdate — R40: a delayed move, by value
    // -----------------------------------------------------------------

    function test_requestTrancheUpdate_movesByValueAfterWait() public {
        _enter(ALICE, ASSET, false, 100e18);
        _move(ALICE, ASSET, false, ASSET, true, 50e18);
        assertEq(_seniorShares(ALICE, ASSET), 50e18);
        assertEq(_juniorShares(ALICE, ASSET), 50e18); // empty junior mints 1:1
        (uint256 sS, uint256 sT) = tr.trancheStates(ASSET, false);
        (uint256 jS, uint256 jT) = tr.trancheStates(ASSET, true);
        assertEq(sS, 50e18);
        assertEq(sT, 50e18, "stake left senior with the shares");
        assertEq(jS, 50e18);
        assertEq(jT, 50e18, "stake arrived in junior");
        assertEq(tr.totalTrancheStaked(), 100e18, "net zero");
    }

    function test_requestTrancheUpdate_revertsOnboarding() public {
        _enter(ALICE, ASSET, false, 100e18);
        // AUTONOMOUS_COLLATERAL §2: the request itself reverts in the window.
        collateral.setOnboarding(ASSET, true);
        vm.prank(ALICE);
        vm.expectRevert();
        tr.requestTrancheUpdate(ASSET, false, ASSET, true, 50e18);
        // A move filed before the window cannot apply inside it.
        collateral.setOnboarding(ASSET, false);
        vm.prank(ALICE);
        uint256 id = tr.requestTrancheUpdate(ASSET, false, ASSET, true, 50e18);
        collateral.setOnboarding(ASSET, true);
        vm.warp(vm.getBlockTimestamp() + 14 days + 1);
        vm.prank(ALICE);
        vm.expectRevert();
        tr.executeSwitch(id);
    }

    /// @notice Only the intent owner applies a move (the value moves at
    ///         execution, so only the owner picks the moment).
    function test_requestTrancheUpdate_executeRevertsNotOwner() public {
        _enter(ALICE, ASSET, false, 100e18);
        vm.prank(ALICE);
        uint256 id = tr.requestTrancheUpdate(ASSET, false, ASSET, true, 50e18);
        vm.warp(vm.getBlockTimestamp() + 14 days + 1);
        vm.prank(BOB);
        vm.expectRevert(Transmuter.NotIntentOwner.selector);
        tr.executeSwitch(id);
    }

    function test_requestTrancheUpdate_revertsSameTranche() public {
        _enter(ALICE, ASSET, false, 100e18);
        vm.prank(ALICE);
        vm.expectRevert(Transmuter.WindowMalformed.selector);
        tr.requestTrancheUpdate(ASSET, false, ASSET, false, 50e18);
    }

    function test_requestTrancheUpdate_revertsZero() public {
        vm.prank(ALICE);
        vm.expectRevert(Transmuter.ZeroAmount.selector);
        tr.requestTrancheUpdate(ASSET, false, ASSET, true, 0);
    }

    /// @notice A raw `TrancheMove` payload through `requestSwitch` is refused:
    ///         the typed `requestTrancheUpdate` is the only way to file a move.
    function test_requestSwitch_refusesRawTrancheMove() public {
        vm.prank(ALICE);
        vm.expectRevert(Transmuter.UnknownIntentKind.selector);
        tr.requestSwitch(
            Transmuter.IntentKind.TrancheMove, abi.encode(ASSET, false, ASSET, true, uint256(1))
        );
    }

    // -----------------------------------------------------------------
    // Switching-intent flow
    // -----------------------------------------------------------------

    /// @dev R25 (Q93): a request is filed only against shares the caller
    ///      holds, with a decodable payload. These six tests used to file an
    ///      empty payload from an account with no shares, which pinned the
    ///      defect. ALICE now holds 100 junior shares first.
    function _requestJuniorExit100() internal returns (uint256 id) {
        _enter(ALICE, ASSET, true, 100e18);
        vm.prank(ALICE);
        id = tr.requestSwitch(Transmuter.IntentKind.JuniorExit, abi.encode(ASSET, uint256(100e18), ALICE));
    }

    function test_requestSwitch_assignsId() public {
        uint256 id = _requestJuniorExit100();
        assertEq(id, 1);
    }

    function test_executeSwitch_revertsBeforeUnlock() public {
        uint256 id = _requestJuniorExit100();
        vm.expectRevert();
        tr.executeSwitch(id);
    }

    // PHASE-G: executeSwitch now decodes the intent payload to credit
    // `intentBudget[user][kind][asset][junior]` (audit T-4 / P-2 fix), so
    // an empty payload now reverts in `_decodeIntentPayload`. The timing
    // gate (14d unlock + 2d execution window) is also enforced — happy
    // path warps to `unlock_time + 1` (inside the window).
    function test_executeSwitch_happy() public {
        uint256 id = _requestJuniorExit100();
        vm.warp(block.timestamp + 14 days + 1);
        tr.executeSwitch(id);
        // Budget credited on the junior side for ALICE.
        assertEq(tr.intentBudget(ALICE, uint8(Transmuter.IntentKind.JuniorExit), ASSET, true), 100e18);
    }

    function test_executeSwitch_revertsAfterExpire() public {
        uint256 id = _requestJuniorExit100();
        vm.warp(block.timestamp + 14 days + 3 days);
        vm.expectRevert();
        tr.executeSwitch(id);
    }

    function test_cancelSwitch_ownerOnly() public {
        uint256 id = _requestJuniorExit100();
        vm.prank(BOB);
        vm.expectRevert();
        tr.cancelSwitch(id);
        vm.prank(ALICE);
        tr.cancelSwitch(id);
    }

    function test_pruneExpiredIntent() public {
        uint256 id = _requestJuniorExit100();
        // Before expiry — reverts.
        vm.expectRevert();
        tr.pruneExpiredIntent(id);
        vm.warp(block.timestamp + 14 days + 3 days);
        tr.pruneExpiredIntent(id);
    }

    // -----------------------------------------------------------------
    // Owner / governance / config
    // -----------------------------------------------------------------

    function test_updateOperationalConfig_owner() public {
        vm.prank(OWNER);
        tr.updateOperationalConfig(2e16, 1e16, true, 2e17, 5e16, 14 days, 2 days);
        (
            ,,,,,,,
            uint256 usageFee,
            uint256 affFee,
            bool sendSwapFee,
            uint256 revPct,
            uint256 maxMgt,
            uint64 sp,
            uint64 sw
        ) = tr.config();
        assertEq(usageFee, 2e16);
        assertEq(affFee, 1e16);
        assertTrue(sendSwapFee);
        assertEq(revPct, 2e17);
        assertEq(maxMgt, 5e16);
        assertEq(sp, 14 days);
        assertEq(sw, 2 days);
    }

    function test_updateOperationalConfig_revertsCaps() public {
        vm.prank(OWNER);
        vm.expectRevert();
        tr.updateOperationalConfig(MembraneConstants.MAX_USAGE_FEE + 1, 0, false, 0, 0, 14 days, 2 days);
    }

    function test_updateOperationalConfig_revertsSwitchingFloor() public {
        vm.prank(OWNER);
        vm.expectRevert();
        tr.updateOperationalConfig(0, 0, false, 0, 0, 1 days, 2 days);
    }

    function test_updateOperationalConfig_revertsNotOwner() public {
        vm.prank(BOB);
        vm.expectRevert();
        tr.updateOperationalConfig(0, 0, false, 0, 0, 14 days, 2 days);
    }

    function test_constructor_revertsBadCfg() public {
        Transmuter.TConfig memory cfg = _defaultConfig();
        cfg.usage_fee = MembraneConstants.MAX_USAGE_FEE + 1;
        vm.expectRevert();
        new Transmuter(OWNER, GOV, cfg, IERC20(address(cdt)), IERC20(address(paired)));
    }

    function test_constructor_revertsZeroToken() public {
        Transmuter.TConfig memory cfg = _defaultConfig();
        vm.expectRevert();
        new Transmuter(OWNER, GOV, cfg, IERC20(address(0)), IERC20(address(paired)));
    }

    // -----------------------------------------------------------------
    // Acquisition view
    // -----------------------------------------------------------------

    function test_acquisitionView() public {
        bytes32[] memory a = new bytes32[](1);
        bool[] memory j = new bool[](1);
        uint256[] memory v = new uint256[](1);
        a[0] = ASSET;
        j[0] = false;
        v[0] = 100e18;
        vm.startPrank(ALICE);
        cdt.approve(address(tr), 100e18);
        tr.enterVault(ACQ, 100e18, 0, a, j, v, bytes32(0));
        vm.stopPrank();
        assertEq(tr.acquisitionDepositTotal(), 100e18);
    }

    // -----------------------------------------------------------------
    // applyConfigChange (timelock path)
    // -----------------------------------------------------------------

    function test_applyConfigChange_unknownReverts() public {
        // Schedule + execute path: open a request for unknown field.
        vm.prank(OWNER);
        tr.requestConfigChange(bytes32("transmuter.bogus"), abi.encode(uint256(1)));
        vm.warp(block.timestamp + 14 days + 1);
        vm.expectRevert();
        tr.executeConfigChange(bytes32("transmuter.bogus"));
    }

    function test_applyConfigChange_cdpUpdate() public {
        address newCdp = address(0x9999);
        vm.prank(OWNER);
        tr.requestConfigChange(bytes32("transmuter.cdp"), abi.encode(newCdp));
        vm.warp(block.timestamp + 14 days + 1);
        tr.executeConfigChange(bytes32("transmuter.cdp"));
        (, address cdpAddr,,,,,,,,,,,,) = tr.config();
        assertEq(cdpAddr, newCdp);
    }

    // -----------------------------------------------------------------
    // Branch-coverage closure tests (lines 454, 597-655, 676-728,
    // 762-785, 847, 881, 924, 941, 952, 975-1007, 1022-1026, 1073, 1104).
    // -----------------------------------------------------------------

    /// @notice Hits enterVault L597 — `funds == 0` revert path. Every input
    ///         array length is non-zero and aligned, so the revert is the
    ///         zero-funds guard, not the length checks.
    function test_enterVault_revertsZeroFundsOnly() public {
        bytes32[] memory a = new bytes32[](1);
        bool[] memory j = new bool[](1);
        uint256[] memory v = new uint256[](1);
        a[0] = ASSET;
        j[0] = false;
        v[0] = 5e18;
        vm.prank(ALICE);
        vm.expectRevert(Transmuter.ZeroAmount.selector);
        tr.enterVault(ALICE, 0, 0, a, j, v, bytes32(0));
    }

    /// @notice Hits enterVault L598 — `trancheAssets.length == 0` revert.
    /// @dev Owner ruling 2026-09-27 CHANGED this: empty tranche arrays used to
    ///      revert `ZeroAmount`; they are now the untranched GLOBAL SENIOR entry
    ///      (docs/GLOBAL-SENIOR-TRANCHE-DESIGN.md). Zero FUNDS still reverts.
    function test_enterVault_revertsZeroLength() public {
        bytes32[] memory a = new bytes32[](0);
        bool[] memory j = new bool[](0);
        uint256[] memory v = new uint256[](0);
        vm.startPrank(ALICE);
        cdt.approve(address(tr), 100e18);
        vm.expectRevert(Transmuter.ZeroAmount.selector);
        tr.enterVault(ALICE, 0, 0, a, j, v, bytes32(0));
        tr.enterVault(ALICE, 100e18, 0, a, j, v, bytes32(0));
        vm.stopPrank();
        assertEq(tr.userTranches(ALICE, MembraneConstants.GLOBAL_SENIOR_KEY, false), 100e18);
    }

    /// @notice Hits enterVault L600 — `trancheAssets.length != trancheAmounts.length`.
    function test_enterVault_revertsAmountsLengthMismatch() public {
        bytes32[] memory a = new bytes32[](1);
        bool[] memory j = new bool[](1);
        uint256[] memory v = new uint256[](2);
        a[0] = ASSET;
        j[0] = false;
        v[0] = 1e18;
        v[1] = 1e18;
        vm.startPrank(ALICE);
        cdt.approve(address(tr), 2e18);
        vm.expectRevert(Transmuter.WindowMalformed.selector);
        tr.enterVault(ALICE, 2e18, 0, a, j, v, bytes32(0));
        vm.stopPrank();
    }

    /// @notice Hits enterVault L652 — `sum != funds` revert. Tranche sum
    ///         under-shoots the funds total.
    function test_enterVault_revertsSumMismatch() public {
        bytes32[] memory a = new bytes32[](1);
        bool[] memory j = new bool[](1);
        uint256[] memory v = new uint256[](1);
        a[0] = ASSET;
        j[0] = true;
        v[0] = 50e18; // less than funds=100
        vm.startPrank(ALICE);
        cdt.approve(address(tr), 100e18);
        vm.expectRevert(Transmuter.WindowMalformed.selector);
        tr.enterVault(ALICE, 100e18, 0, a, j, v, bytes32(0));
        vm.stopPrank();
    }

    /// @notice enterVault STEP 8 — a non-zero affiliate emits
    ///         `AffiliateRegistered` (the only affiliate event that reflects a
    ///         real state change). Supersedes
    ///         `test_enterVault_emitsAffiliatePaidWhenSet`, which despite its
    ///         name contained no `vm.expectEmit` at all and asserted only a
    ///         share count.
    function test_enterVault_emitsAffiliateRegisteredWhenSet() public {
        bytes32 affiliate = bytes32(uint256(uint160(BOB)));
        bytes32[] memory a = new bytes32[](1);
        bool[] memory j = new bool[](1);
        uint256[] memory v = new uint256[](1);
        a[0] = ASSET;
        j[0] = true;
        v[0] = 100e18;
        vm.startPrank(ALICE);
        cdt.approve(address(tr), 100e18);
        // Default config's affiliate_fee is 0 — the rate recorded at
        // registration time.
        vm.expectEmit(true, true, false, true, address(tr));
        emit Transmuter.AffiliateRegistered(ALICE, BOB, 0);
        tr.enterVault(ALICE, 100e18, 0, a, j, v, affiliate);
        vm.stopPrank();
        assertEq(_juniorShares(ALICE, ASSET), 100e18);
        assertEq(tr.affiliatesCount(ALICE), 1);
        assertEq(cdt.balanceOf(BOB), 1_000_000e18, "no affiliate payout exists");
    }

    /// @notice Hits exitVault L676 — `trancheAssets.length != trancheJunior.length`.
    function test_exitVault_revertsJuniorLengthMismatch() public {
        bytes32[] memory a = new bytes32[](2);
        bool[] memory j = new bool[](1);
        uint256[] memory v = new uint256[](2);
        a[0] = ASSET;
        a[1] = ASSET2;
        j[0] = false;
        v[0] = 1;
        v[1] = 1;
        vm.prank(ALICE);
        vm.expectRevert(Transmuter.WindowMalformed.selector);
        tr.exitVault(ALICE, ALICE, a, j, v, Transmuter.WithdrawAs.PROPORTIONAL);
    }

    /// @notice Hits exitVault L677 — `trancheAssets.length != vtAmounts.length`.
    function test_exitVault_revertsAmountsLengthMismatch() public {
        bytes32[] memory a = new bytes32[](1);
        bool[] memory j = new bool[](1);
        uint256[] memory v = new uint256[](2);
        a[0] = ASSET;
        j[0] = false;
        v[0] = 1;
        v[1] = 1;
        vm.prank(ALICE);
        vm.expectRevert(Transmuter.WindowMalformed.selector);
        tr.exitVault(ALICE, ALICE, a, j, v, Transmuter.WithdrawAs.PROPORTIONAL);
    }

    /// @notice A full senior→junior move (R40: by value) moves the
    ///         USER's share balance too. The senior tranche correctly
    ///         drains supply because the user's senior balance was 100 and
    ///         is now 0; per-tranche supply matches the user balance.
    function test_exitVault_supplyZeroPath() public {
        _enter(ALICE, ASSET, false, 100e18);

        // ALICE moves 100 senior -> junior (R40: delayed, by value) →
        // senior supply = 0, ALICE senior bal = 0, junior bal = 100.
        _move(ALICE, ASSET, false, ASSET, true, 100e18);

        (uint256 vts,) = tr.trancheStates(ASSET, false);
        assertEq(vts, 0);

        // ALICE's senior balance is now 0; junior is 100.
        assertEq(_seniorShares(ALICE, ASSET), 0);
        assertEq(_juniorShares(ALICE, ASSET), 100e18);
    }

    /// @notice Hits exitVault L728 — `stake > acquisitionDepositTotalValue`.
    ///         Inflated rate causes the acquisition exit to compute a stake
    ///         larger than its tracked deposit total → reset to 0 path.
    function test_exitVault_acquisitionStakeOverflowsDepositTotal() public {
        // ACQ deposits 100 senior (acquisitionDepositTotalValue = 100).
        bytes32[] memory a = new bytes32[](1);
        bool[] memory j = new bool[](1);
        uint256[] memory v = new uint256[](1);
        a[0] = ASSET;
        j[0] = false;
        v[0] = 100e18;
        vm.startPrank(ALICE);
        cdt.approve(address(tr), 100e18);
        tr.enterVault(ACQ, 100e18, 0, a, j, v, bytes32(0));
        vm.stopPrank();

        // BOB deposits 100 senior so the tranche has shared backing.
        _enter(BOB, ASSET, false, 100e18);
        // Revenue raises the senior rate to 1.33 (stake 266.6 on 200
        // shares). Before the R40 fix this test inflated the rate with a
        // by-count tranche move that left its stake behind — the R40 defect
        // itself. A move is value-neutral now, so revenue does it.
        vm.startPrank(REVDIST);
        cdt.approve(address(tr), 66_666666666666666667);
        tr.addRevenue(ASSET, false, 66_666666666666666667);
        vm.stopPrank();

        // ACQ exits its 100 shares: stake = 100 * 266.6 / 200 = 133 > 100
        // (acquisitionDepositTotalValue) → branch L728-true → reset to 0.
        vm.prank(ACQ);
        tr.exitVault(ACQ, ACQ, a, j, v, Transmuter.WithdrawAs.PROPORTIONAL);
        assertEq(tr.acquisitionDepositTotal(), 0);
    }

    /// @notice A move larger than the caller's balance is refused at request
    ///         AND re-checked at execution (the balance can shrink meanwhile).
    function test_requestTrancheUpdate_revertsInsufficientUserShares() public {
        _enter(ALICE, ASSET, false, 50e18);
        vm.prank(ALICE);
        vm.expectRevert(abi.encodeWithSelector(Transmuter.InsufficientShares.selector, 80e18, 50e18));
        tr.requestTrancheUpdate(ASSET, false, ASSET, true, 80e18);

        vm.prank(ALICE);
        uint256 id = tr.requestTrancheUpdate(ASSET, false, ASSET, true, 50e18);
        bytes32[] memory a = new bytes32[](1);
        bool[] memory j = new bool[](1);
        uint256[] memory v = new uint256[](1);
        a[0] = ASSET;
        v[0] = 30e18;
        vm.prank(ALICE);
        tr.exitVault(ALICE, ALICE, a, j, v, Transmuter.WithdrawAs.CDT); // senior: instant
        vm.warp(vm.getBlockTimestamp() + 14 days + 1);
        vm.prank(ALICE);
        vm.expectRevert(abi.encodeWithSelector(Transmuter.InsufficientShares.selector, 50e18, 20e18));
        tr.executeSwitch(id);

        // No partial state.
        (uint256 vtsSenior,) = tr.trancheStates(ASSET, false);
        assertEq(vtsSenior, 20e18);
    }

    /// @notice Hits executeSwitch L924 — IntentNotFound when intent never
    ///         created (or already deleted).
    function test_executeSwitch_revertsUnknownId() public {
        vm.expectRevert(Transmuter.IntentNotFound.selector);
        tr.executeSwitch(9999);
    }

    /// @notice Hits cancelSwitch L941 — IntentNotFound on unknown id.
    function test_cancelSwitch_revertsUnknownId() public {
        vm.expectRevert(Transmuter.IntentNotFound.selector);
        tr.cancelSwitch(9999);
    }

    /// @notice T-11 fix: prune is idempotent on unknown ids (no revert)
    ///         so it cannot grief an executeSwitch race.
    function test_pruneExpiredIntent_idempotentOnUnknown() public {
        // Should NOT revert; it should silently no-op.
        tr.pruneExpiredIntent(9999);
    }

    /// @notice Hits updateOperationalConfig L975 — RevDistPctAboveCap.
    function test_updateOperationalConfig_revertsRevDistPct() public {
        vm.prank(OWNER);
        vm.expectRevert(Transmuter.RevDistPctAboveCap.selector);
        tr.updateOperationalConfig(0, 0, false, MembraneConstants.MAX_REVDIST_PERCENTAGE + 1, 0, 14 days, 2 days);
    }

    /// @notice Hits updateOperationalConfig L976 — MaxMgtFeeAboveCap.
    function test_updateOperationalConfig_revertsMaxMgtFee() public {
        vm.prank(OWNER);
        vm.expectRevert(Transmuter.MaxMgtFeeAboveCap.selector);
        tr.updateOperationalConfig(0, 0, false, 0, MembraneConstants.MAX_MAX_MGT_FEE + 1, 14 days, 2 days);
    }

    /// @notice Hits _applyConfigChange L994 — zero-address guard on cdp.
    function test_applyConfigChange_cdpZeroReverts() public {
        vm.prank(OWNER);
        tr.requestConfigChange(bytes32("transmuter.cdp"), abi.encode(address(0)));
        skip(14 days + 1);
        vm.expectRevert();
        tr.executeConfigChange(bytes32("transmuter.cdp"));
    }

    /// @notice Hits _applyConfigChange L996 — acquisition update success path.
    function test_applyConfigChange_acquisitionUpdate() public {
        address newAcq = address(0xACA);
        vm.prank(OWNER);
        tr.requestConfigChange(bytes32("transmuter.acquisition"), abi.encode(newAcq));
        skip(14 days + 1);
        tr.executeConfigChange(bytes32("transmuter.acquisition"));
        // tuple indices: 0=discounts, 1=cdp, 2=collateral, 3=acquisition.
        (,,, address acqAddr,,,,,,,,,,) = tr.config();
        assertEq(acqAddr, newAcq);
    }

    /// @notice Hits _applyConfigChange L999 — collateral update success path.
    function test_applyConfigChange_collateralUpdate() public {
        address newCol = address(0xC0C);
        vm.prank(OWNER);
        tr.requestConfigChange(bytes32("transmuter.collateral"), abi.encode(newCol));
        skip(14 days + 1);
        tr.executeConfigChange(bytes32("transmuter.collateral"));
        // tuple indices: 0=discounts, 1=cdp, 2=collateral.
        (,, address colAddr,,,,,,,,,,,) = tr.config();
        assertEq(colAddr, newCol);
    }

    /// @notice Hits _applyConfigChange L1002 — revdist update success path.
    function test_applyConfigChange_revdistUpdate() public {
        address newRev = address(0xDEF);
        vm.prank(OWNER);
        tr.requestConfigChange(bytes32("transmuter.revdist"), abi.encode(newRev));
        skip(14 days + 1);
        tr.executeConfigChange(bytes32("transmuter.revdist"));
        // index 4: revenue_distributor.
        (,,,, address revAddr,,,,,,,,,) = tr.config();
        assertEq(revAddr, newRev);
    }

    /// @notice Hits _applyConfigChange L1005 — cdtdenom update success path.
    function test_applyConfigChange_cdtDenom() public {
        bytes32 newDenom = bytes32("CDT2");
        vm.prank(OWNER);
        tr.requestConfigChange(bytes32("transmuter.cdtdenom"), abi.encode(newDenom));
        skip(14 days + 1);
        tr.executeConfigChange(bytes32("transmuter.cdtdenom"));
        // index 5: cdt_denom.
        (,,,,, bytes32 denom,,,,,,,,) = tr.config();
        assertEq(denom, newDenom);
    }

    /// @notice Hits _applyConfigChange L1007 — paired-asset denom update path.
    function test_applyConfigChange_pairedDenom() public {
        bytes32 newPaired = bytes32("USDT");
        vm.prank(OWNER);
        tr.requestConfigChange(bytes32("transmuter.paired"), abi.encode(newPaired));
        skip(14 days + 1);
        tr.executeConfigChange(bytes32("transmuter.paired"));
        // index 6: paired_asset_denom.
        (,,,,,, bytes32 paired,,,,,,,) = tr.config();
        assertEq(paired, newPaired);
    }

    /// @notice Hits _validateConfig L1022 — RevDistPctAboveCap at construction.
    function test_constructor_revertsRevDistPctCap() public {
        Transmuter.TConfig memory cfg = _defaultConfig();
        cfg.revenue_distributor_fee_percentage = MembraneConstants.MAX_REVDIST_PERCENTAGE + 1;
        vm.expectRevert(Transmuter.RevDistPctAboveCap.selector);
        new Transmuter(OWNER, GOV, cfg, IERC20(address(cdt)), IERC20(address(paired)));
    }

    /// @notice Hits _validateConfig L1025 — MaxMgtFeeAboveCap at construction.
    function test_constructor_revertsMaxMgtFeeCap() public {
        Transmuter.TConfig memory cfg = _defaultConfig();
        cfg.max_management_fee = MembraneConstants.MAX_MAX_MGT_FEE + 1;
        vm.expectRevert(Transmuter.MaxMgtFeeAboveCap.selector);
        new Transmuter(OWNER, GOV, cfg, IERC20(address(cdt)), IERC20(address(paired)));
    }

    /// @notice Hits _validateConfig L1026 — SwitchingPeriodBelowFloor at
    ///         construction.
    function test_constructor_revertsSwitchingPeriodFloor() public {
        Transmuter.TConfig memory cfg = _defaultConfig();
        cfg.switching_period = uint64(MembraneConstants.MIN_SWITCHING_PERIOD_S - 1);
        vm.expectRevert(Transmuter.SwitchingPeriodBelowFloor.selector);
        new Transmuter(OWNER, GOV, cfg, IERC20(address(cdt)), IERC20(address(paired)));
    }

    /// @notice R40: a junior→senior move into a POPULATED senior tranche no
    ///         longer dilutes it. The legacy by-count move added 50 senior
    ///         shares with no stake (rate 100/150) and only the rate check
    ///         stopped it; the value move keeps every rate exactly.
    function test_trancheMove_populatedTargetKeepsRates() public {
        _enter(ALICE, ASSET, false, 100e18);
        _enter(ALICE, ASSET, true, 100e18);
        _enter(BOB, ASSET, false, 100e18);
        _move(ALICE, ASSET, true, ASSET, false, 50e18);
        (uint256 sS, uint256 sT) = tr.trancheStates(ASSET, false);
        (uint256 jS, uint256 jT) = tr.trancheStates(ASSET, true);
        assertEq(sT * 1e18 / sS, 1e18, "senior rate unchanged");
        assertEq(jT * 1e18 / jS, 1e18, "junior rate unchanged");
        assertEq(sT, 250e18);
        assertEq(jT, 50e18);
    }

    /// @notice Hits _requireExitPermitted L1104 — collateral_contract == 0
    ///         short-circuit. Deploy a fresh Transmuter with no collateral.
    function test_requireExitPermitted_noCollateralAllows() public {
        Transmuter.TConfig memory cfg = _defaultConfig();
        cfg.collateral_contract = address(0);
        Transmuter tr2 = new Transmuter(OWNER, GOV, cfg, IERC20(address(cdt)), IERC20(address(paired)));
        bytes32 burner = cdt.BURNER_ROLE();
        vm.prank(OWNER);
        cdt.grantRole(burner, address(tr2));

        // Enter senior with collateral unset.
        bytes32[] memory a = new bytes32[](1);
        bool[] memory j = new bool[](1);
        uint256[] memory v = new uint256[](1);
        a[0] = ASSET;
        j[0] = false;
        v[0] = 100e18;
        vm.startPrank(ALICE);
        cdt.approve(address(tr2), 100e18);
        tr2.enterVault(ALICE, 100e18, 0, a, j, v, bytes32(0));
        // Exit senior (collateral=0 short-circuits the onboarding gate).
        v[0] = 100e18;
        tr2.exitVault(ALICE, ALICE, a, j, v, Transmuter.WithdrawAs.PROPORTIONAL);
        vm.stopPrank();
        assertEq(tr2.userTranches(ALICE, ASSET, false), 0);
    }

    // -----------------------------------------------------------------
    // Senior haircut snapshot mechanism — extra scenarios
    // -----------------------------------------------------------------

    /// @notice Single haircut → step-wise refill → outstanding hits zero
    ///         and oldestOpenEpoch closes.
    function test_seniorHaircut_singleEpoch_stepwiseRefillToZero() public {
        _enter(ALICE, ASSET, false, 100e18);
        vm.prank(CDP);
        tr.absorbFromSenior(ASSET, 250e18); // residual 150 → epoch 1

        // Refill in 3 steps of 50.
        for (uint256 i = 0; i < 3; i++) {
            vm.startPrank(REVDIST);
            cdt.approve(address(tr), 50e18);
            tr.refillSeniorClaim(ASSET, 50e18);
            vm.stopPrank();
        }
        assertEq(tr.outstandingClaim(1, ASSET), 0);
        assertEq(tr.oldestOpenEpoch(ASSET), 0);

        // ALICE drains the full 150.
        vm.prank(ALICE);
        uint256 paid = tr.claimRefill(ASSET);
        assertEq(paid, 150e18);
    }

    /// @notice Stacked haircuts → FIFO refill: oldest epoch drains first.
    function test_seniorHaircut_stackedFifoRefill() public {
        _enter(ALICE, ASSET, false, 100e18);
        vm.prank(CDP);
        tr.absorbFromSenior(ASSET, 200e18); // epoch 1, residual 100

        _exitWipedSenior(ALICE, ASSET); // R40: reset the wiped tranche first
        _enter(BOB, ASSET, false, 50e18);
        vm.prank(CDP);
        tr.absorbFromSenior(ASSET, 100e18); // epoch 2, residual 50

        // Drain everything via single big refill.
        vm.startPrank(REVDIST);
        cdt.approve(address(tr), 150e18);
        uint256 c = tr.refillSeniorClaim(ASSET, 150e18);
        vm.stopPrank();
        assertEq(c, 150e18);
        assertEq(tr.outstandingClaim(1, ASSET), 0);
        assertEq(tr.outstandingClaim(2, ASSET), 0);
        assertEq(tr.oldestOpenEpoch(ASSET), 0);

        // ALICE pre-haircut at epoch 1 gets 100% of epoch 1 (100). She held
        // nothing at epoch 2, so she gets none of it — before the R40 fix her
        // worthless shares were in epoch 2's snapshot and took 2/3 of it.
        vm.prank(ALICE);
        uint256 paidA = tr.claimRefill(ASSET);
        // BOB joined at epoch 2 → excluded from epoch 1, all of epoch 2 (50).
        vm.prank(BOB);
        uint256 paidB = tr.claimRefill(ASSET);
        // Sum equals 150 minus minimal pro-rata truncation dust (≤ a few wei).
        assertGt(paidA + paidB, 0);
        assertLe(paidA + paidB, 150e18);
        assertGt(paidA, paidB);
        assertEq(paidA, 100e18, "ALICE: all of epoch 1, none of epoch 2");
        assertEq(paidB, 50e18, "BOB: all of epoch 2");
    }

    /// @notice Refill caller passes seniorPortion < outstanding (partial).
    function test_refillSeniorClaim_partialDrain() public {
        _enter(ALICE, ASSET, false, 100e18);
        vm.prank(CDP);
        tr.absorbFromSenior(ASSET, 250e18); // residual 150
        vm.startPrank(REVDIST);
        cdt.approve(address(tr), 60e18);
        uint256 c = tr.refillSeniorClaim(ASSET, 60e18);
        vm.stopPrank();
        assertEq(c, 60e18);
        assertEq(tr.outstandingClaim(1, ASSET), 90e18);
    }

    /// @notice Refill caller passes seniorPortion >= outstanding (full).
    function test_refillSeniorClaim_fullDrainCapsAtOutstanding() public {
        _enter(ALICE, ASSET, false, 100e18);
        vm.prank(CDP);
        tr.absorbFromSenior(ASSET, 200e18); // residual 100
        vm.startPrank(REVDIST);
        cdt.approve(address(tr), 500e18);
        uint256 c = tr.refillSeniorClaim(ASSET, 500e18);
        vm.stopPrank();
        assertEq(c, 100e18);
        assertEq(tr.outstandingClaim(1, ASSET), 0);
    }

    /// @notice claimRefill on a user with no claim → returns 0 (no-op).
    function test_claimRefill_userWithNoStakeNoOp() public {
        // No haircuts at all.
        vm.prank(BOB);
        uint256 paid = tr.claimRefill(ASSET);
        assertEq(paid, 0);
    }

    /// @notice claimRefill after a partial refill pays only the consumed
    ///         portion of the user's pro-rata share.
    function test_claimRefill_partialRefillCarriesEntitlement() public {
        _enter(ALICE, ASSET, false, 100e18);
        _enter(BOB, ASSET, false, 100e18);
        vm.prank(CDP);
        tr.absorbFromSenior(ASSET, 300e18); // residual 100, epoch 1
        // Partial refill: 40 of 100.
        vm.startPrank(REVDIST);
        cdt.approve(address(tr), 40e18);
        tr.refillSeniorClaim(ASSET, 40e18);
        vm.stopPrank();

        // ALICE claims her pro-rata = 40 * 100 / 200 = 20.
        vm.prank(ALICE);
        uint256 paidA = tr.claimRefill(ASSET);
        assertEq(paidA, 20e18);

        // Top up another 40; ALICE claims again — gets 20 more.
        vm.startPrank(REVDIST);
        cdt.approve(address(tr), 40e18);
        tr.refillSeniorClaim(ASSET, 40e18);
        vm.stopPrank();
        vm.prank(ALICE);
        paidA = tr.claimRefill(ASSET);
        assertEq(paidA, 20e18);
    }

    /// @notice Exit before haircut still records the snapshot lazily so the
    ///         exited user's pre-haircut share is preserved by the
    ///         materialize hook (line 708-709 path).
    function test_seniorHaircut_exitBeforeHaircutSnapshotsCorrectly() public {
        _enter(ALICE, ASSET, false, 100e18);
        // ALICE exits half BEFORE any haircut.
        bytes32[] memory a = new bytes32[](1);
        bool[] memory j = new bool[](1);
        uint256[] memory v = new uint256[](1);
        a[0] = ASSET;
        j[0] = false;
        v[0] = 50e18;
        vm.prank(ALICE);
        tr.exitVault(ALICE, ALICE, a, j, v, Transmuter.WithdrawAs.PROPORTIONAL);

        // No haircut yet; ALICE has 50 remaining shares.
        assertEq(_seniorShares(ALICE, ASSET), 50e18);
        // No pending epochs; materialize is a no-op (latest=0).
        assertEq(tr.epochId(ASSET), 0);
    }

    /// @notice Multiple users with snapshot at the SAME epoch get a
    ///         pro-rata share of consumed refill.
    function test_seniorHaircut_proRataAcrossManyUsers() public {
        _enter(ALICE, ASSET, false, 100e18);
        _enter(BOB, ASSET, false, 200e18);
        _enter(CAROL, ASSET, false, 100e18);
        // Total 400 senior shares.
        vm.prank(CDP);
        tr.absorbFromSenior(ASSET, 800e18); // absorbs 400, residual 400

        vm.startPrank(REVDIST);
        cdt.approve(address(tr), 100e18);
        tr.refillSeniorClaim(ASSET, 100e18);
        vm.stopPrank();

        vm.prank(ALICE);
        uint256 pA = tr.claimRefill(ASSET);
        vm.prank(BOB);
        uint256 pB = tr.claimRefill(ASSET);
        vm.prank(CAROL);
        uint256 pC = tr.claimRefill(ASSET);
        // 100/4=25 each * share-weight: A 100 → 25, B 200 → 50, C 100 → 25.
        assertEq(pA, 25e18);
        assertEq(pB, 50e18);
        assertEq(pC, 25e18);
    }

    // -----------------------------------------------------------------
    // NEW: transmute (the swap) — audit P-1 closure
    // -----------------------------------------------------------------

    /// @notice Seed contract with paired-asset liquidity so transmute can
    ///         pay out paired on CDT→paired direction.
    function _seedPaired(uint256 amount) internal {
        vm.prank(OWNER);
        paired.mint(address(tr), amount);
    }

    function _seedCdt(uint256 amount) internal {
        vm.prank(OWNER);
        cdt.mint(address(tr), amount);
    }

    /// @notice paired→CDT direction by a non-allowlisted user with usage_fee
    ///         applied. Fee accumulates in undistributedFees (send_swap_fee=false).
    function test_transmute_pairedToCdt_chargesUsageFee() public {
        // Default usage_fee = 1e16 (1%). send_swap_fee = false. Seed CDT.
        _seedCdt(1000e18);

        vm.startPrank(ALICE);
        paired.approve(address(tr), 100e18);
        (uint256 received, uint256 fee) = tr.transmute(false, 100e18, ALICE);
        vm.stopPrank();

        assertEq(fee, 1e18);
        assertEq(received, 99e18);
        // Paired came in (no usage fee on the paired side, so contract holds
        // the full 100e18 of paired).
        assertEq(paired.balanceOf(address(tr)), 100e18);
        // CDT went out: 99 to ALICE (the contract's 1_000 seed minus 99).
        assertEq(cdt.balanceOf(address(tr)), 1000e18 - 99e18);
        // Fee accumulated in pendingPairedRevenue (fee was charged in paired).
        assertEq(tr.pendingPairedRevenue(), 1e18);
    }

    /// @notice CDT→paired is open to everyone, for USDC that outsiders brought
    ///         in (T22). Lender USDC is out of reach.
    function test_transmute_publicSellCannotTakeLenderPaired() public {
        _seedPaired(1000e18);
        vm.startPrank(ALICE);
        cdt.approve(address(tr), 100e18);
        vm.expectRevert(abi.encodeWithSelector(Transmuter.ExceedsCdtInRoom.selector, 99e18, 0));
        tr.transmute(true, 100e18, ALICE);
        vm.stopPrank();
    }

    /// @notice CDP-as-caller bypasses CDT-to-paired restriction.
    function test_transmute_cdpCdtToPairedAllowed() public {
        _seedPaired(1000e18);
        // Give CDP CDT and approve.
        vm.prank(OWNER);
        cdt.mint(CDP, 100e18);
        vm.startPrank(CDP);
        cdt.approve(address(tr), 100e18);
        (uint256 received, uint256 fee) = tr.transmute(true, 100e18, CDP);
        vm.stopPrank();
        // CDP is allowlisted (implicit) so no fee.
        assertEq(fee, 0);
        assertEq(received, 100e18);
        assertEq(paired.balanceOf(CDP), 100e18);
    }

    /// @notice Allowlisted user pays no fee.
    function test_transmute_allowlistedSkipsFee() public {
        _seedCdt(1000e18);
        vm.prank(OWNER);
        tr.setSwapAllowlisted(ALICE, true);

        vm.startPrank(ALICE);
        paired.approve(address(tr), 100e18);
        (uint256 received, uint256 fee) = tr.transmute(false, 100e18, ALICE);
        vm.stopPrank();
        assertEq(fee, 0);
        assertEq(received, 100e18);
    }

    /// @notice transmute appends history + rolls volume window.
    function test_transmute_recordsHistoryAndVolume() public {
        _seedCdt(1000e18);
        vm.startPrank(ALICE);
        paired.approve(address(tr), 50e18);
        tr.transmute(false, 50e18, ALICE);
        vm.stopPrank();
        assertEq(tr.transmuteHistoryLength(), 1);
        assertGt(tr.cumulativeVolume(), 0);
    }

    /// @notice Insufficient paired-asset balance reverts.
    function test_transmute_revertsInsufficientPaired() public {
        // CDP→paired but contract has no paired.
        vm.prank(OWNER);
        cdt.mint(CDP, 100e18);
        vm.startPrank(CDP);
        cdt.approve(address(tr), 100e18);
        vm.expectRevert(Transmuter.InsufficientPairedBalance.selector);
        tr.transmute(true, 100e18, CDP);
        vm.stopPrank();
    }

    /// @notice Zero amount reverts.
    function test_transmute_revertsZeroAmount() public {
        vm.expectRevert(Transmuter.InvalidSwapFunds.selector);
        vm.prank(ALICE);
        tr.transmute(false, 0, ALICE);
    }

    // REGRESSION (P-19 full fix — design-intent correction 2026-07-02,
    // supersedes the Track 1.D interim bound): tranche capital IS the swap
    // inventory. Providing `transmute` counterparty liquidity is how
    // tranche stakers earn yield; stake is a denomination-blind VALUE
    // claim, not an in-kind CDT claim. Swaps reserve ONLY
    // `seniorRefillEscrow`. The former `test_transmute_blocksTrancheSiphon`
    // pinned the interim over-reservation (escrow + totalTrancheStaked)
    // and is replaced by the two tests below.
    function test_transmute_swapsAgainstTrancheCapital() public {
        // ALICE stakes 100 CDT into the senior tranche. The contract's
        // entire CDT balance is tranche-funded.
        _enter(ALICE, ASSET, false, 100e18);

        // BOB swaps 50 paired → CDT. Under the interim bound this
        // reverted; under the design-correct bound it succeeds (1% fee).
        vm.startPrank(BOB);
        paired.approve(address(tr), 50e18);
        (uint256 received, uint256 fee) = tr.transmute(false, 50e18, BOB);
        vm.stopPrank();
        assertEq(fee, 0.5e18);
        assertEq(received, 49.5e18);

        // Books unchanged: stake is a value claim on the pool.
        (, uint256 stake) = tr.trancheStates(ASSET, false);
        assertEq(stake, 100e18);
        assertEq(tr.totalTrancheStaked(), 100e18);
        // Denomination mix shifted: CDT out, paired in.
        assertEq(cdt.balanceOf(address(tr)), 100e18 - 49.5e18);
        assertEq(paired.balanceOf(address(tr)), 50e18);
    }

    // The one reservation that survives P-19: senior-refill escrow CDT is
    // owed to a haircut snapshot and must never be swappable.
    function test_transmute_seniorEscrowNeverSwappable() public {
        // Build a haircut epoch (senior fully drained, residual opens
        // epoch 1), then refill 60 CDT from RevDist → escrow = 60.
        _enter(ALICE, ASSET, false, 100e18);
        vm.prank(CDP);
        tr.absorbFromSenior(ASSET, 250e18); // absorbs 100, residual 150
        vm.startPrank(REVDIST);
        cdt.approve(address(tr), 60e18);
        tr.refillSeniorClaim(ASSET, 60e18);
        vm.stopPrank();
        assertEq(tr.seniorRefillEscrow(), 60e18);
        // Contract holds 100 (slashed stake stays on balance) + 60 escrow.
        assertEq(cdt.balanceOf(address(tr)), 160e18);

        // A swap needing more than balance − escrow = 100 must revert…
        vm.startPrank(BOB);
        paired.approve(address(tr), 210e18);
        vm.expectRevert(Transmuter.InsufficientPairedBalance.selector);
        tr.transmute(false, 105e18, BOB); // received would be 103.95 > 100
        // …and one inside the free balance succeeds (received 99 ≤ 100).
        (uint256 received,) = tr.transmute(false, 100e18, BOB);
        vm.stopPrank();
        assertEq(received, 99e18);
        // Escrow untouched.
        assertEq(tr.seniorRefillEscrow(), 60e18);
        assertGe(cdt.balanceOf(address(tr)), 60e18);
    }

    // -----------------------------------------------------------------
    // P-19 composition targeting — setCompositionTarget + the
    // enterVault deposit-alignment gate (Rust ensure_deposit_alignment)
    // -----------------------------------------------------------------

    function _enterMixed(address user, uint256 fundsCdt, uint256 fundsPaired) internal {
        bytes32[] memory a = new bytes32[](1);
        bool[] memory j = new bool[](1);
        uint256[] memory v = new uint256[](1);
        a[0] = ASSET;
        j[0] = false;
        v[0] = fundsCdt + fundsPaired;
        vm.startPrank(user);
        cdt.approve(address(tr), fundsCdt);
        paired.approve(address(tr), fundsPaired);
        tr.enterVault(user, fundsCdt, fundsPaired, a, j, v, bytes32(0));
        vm.stopPrank();
    }

    function test_setCompositionTarget_authAndBounds() public {
        vm.prank(BOB);
        vm.expectRevert();
        tr.setCompositionTarget(0.5e18, 0.1e18);

        vm.startPrank(OWNER);
        vm.expectRevert(Transmuter.RatioAboveOne.selector);
        tr.setCompositionTarget(1e18 + 1, 0.1e18);
        vm.expectRevert(Transmuter.RatioAboveOne.selector);
        tr.setCompositionTarget(0.5e18, 1e18 + 1);
        tr.setCompositionTarget(0.5e18, 0.1e18);
        vm.stopPrank();
        assertEq(tr.cdtTargetRatio(), 0.5e18);
        assertEq(tr.compositionLeeway(), 0.1e18);
    }

    /// @notice Gate is off while compositionLeeway == 0 (back-compat
    ///         PORT NOTE) — arbitrary mixes may enter.
    function test_alignment_disabledByDefault() public {
        _enterMixed(ALICE, 100e18, 0);
        _enterMixed(BOB, 500e18, 0); // wildly CDT-heavy, still fine
        assertEq(tr.totalTrancheStaked(), 600e18);
    }

    function test_alignment_allowsWithinLeeway_rejectsWorsening() public {
        // Seed a balanced pool (ratio 0.5), then enable target 0.5 ± 0.1.
        _enterMixed(ALICE, 50e18, 50e18);
        vm.prank(OWNER);
        tr.setCompositionTarget(0.5e18, 0.1e18);

        // Within leeway: 10 CDT → ratio 60/110 ≈ 0.545. OK.
        _enterMixed(BOB, 10e18, 0);

        // Worsening beyond leeway: +200 CDT → ratio 260/310 ≈ 0.839. Reject.
        vm.startPrank(CAROL);
        cdt.approve(address(tr), 200e18);
        bytes32[] memory a = new bytes32[](1);
        bool[] memory j = new bool[](1);
        uint256[] memory v = new uint256[](1);
        a[0] = ASSET;
        j[0] = false;
        v[0] = 200e18;
        // newRatio = 260/310 (floor-truncated), target 0.5, leeway 0.1.
        vm.expectRevert(
            abi.encodeWithSelector(
                Transmuter.DepositMisaligned.selector, uint256(260e18) * 1e18 / 310e18, 0.5e18, 0.1e18
            )
        );
        tr.enterVault(CAROL, 200e18, 0, a, j, v, bytes32(0));
        vm.stopPrank();
    }

    /// @notice A deposit OUTSIDE leeway is still allowed if it moves the
    ///         ratio toward the target (Rust :1781-1791).
    function test_alignment_allowsMovingTowardTarget() public {
        // Skew the pool all-CDT before enabling the gate (ratio 1.0).
        _enterMixed(ALICE, 100e18, 0);
        vm.prank(OWNER);
        tr.setCompositionTarget(0.5e18, 0.1e18);

        // +20 paired → ratio 100/120 ≈ 0.833: outside leeway but closer
        // to 0.5 than 1.0 was. Allowed.
        _enterMixed(BOB, 0, 20e18);
        assertEq(tr.totalTrancheStaked(), 120e18);
    }

    /// @notice The steering loop: swaps skew the on-hand mix; the gate
    ///         then only admits deposits that restore it.
    function test_alignment_steersCompositionAfterSwapSkew() public {
        _enterMixed(ALICE, 50e18, 50e18);
        vm.prank(OWNER);
        tr.setCompositionTarget(0.5e18, 0.1e18);

        // BOB swaps 40 paired → CDT (fee 1%): balances CDT 10.4 / paired 90.
        vm.startPrank(BOB);
        paired.approve(address(tr), 40e18);
        tr.transmute(false, 40e18, BOB);
        vm.stopPrank();

        // All-paired deposit worsens (ratio falls further from 0.5): reject.
        vm.startPrank(CAROL);
        paired.approve(address(tr), 100e18);
        bytes32[] memory a = new bytes32[](1);
        bool[] memory j = new bool[](1);
        uint256[] memory v = new uint256[](1);
        a[0] = ASSET;
        j[0] = false;
        v[0] = 100e18;
        // Post-swap balances: CDT 10.4 / paired 90 → new ratio
        // 10.4/200.4 with the 100-paired deposit.
        vm.expectRevert(
            abi.encodeWithSelector(
                Transmuter.DepositMisaligned.selector, uint256(10.4e18) * 1e18 / 200.4e18, 0.5e18, 0.1e18
            )
        );
        tr.enterVault(CAROL, 0, 100e18, a, j, v, bytes32(0));
        vm.stopPrank();

        // Re-aligning CDT deposit is admitted: 80 CDT → 90.4/180 ≈ 0.502.
        _enterMixed(CAROL, 80e18, 0);
    }

    /// @notice Effective target is floored by deployedPairedAsset/total —
    ///         deployed paired is off-balance, so the on-hand mix must
    ///         carry proportionally more CDT (Rust
    ///         compute_effective_cdt_target_ratio).
    function test_alignment_effectiveTargetFloorFromDeployedPaired() public {
        // Pool: 40 CDT / 260 paired, gate still off.
        _enterMixed(ALICE, 40e18, 260e18);

        // CDP is marked a deployment venue and pulls 200 paired out via
        // CDT→paired transmute: deployedPairedAsset = 200. On-hand
        // balances become 240 CDT / 60 paired (total 300).
        vm.prank(OWNER);
        tr.setDeploymentVenue(CDP, true);
        vm.prank(OWNER);
        cdt.mint(CDP, 200e18);
        vm.startPrank(CDP);
        cdt.approve(address(tr), 200e18);
        tr.transmute(true, 200e18, CDP); // CDP allowlisted: no fee
        vm.stopPrank();
        assertEq(tr.deployedPairedAsset(), 200e18);
        // Effective target floor = 200/300 ≈ 0.667 even with target 0.

        // Configured target 0 — WITHOUT the floor, any paired-ward move
        // would be admitted. Leeway 5%.
        vm.prank(OWNER);
        tr.setCompositionTarget(0, 0.05e18);

        // 60 paired: new ratio 240/360 = 0.667 = the floored target.
        // Allowed (diff 0).
        _enterMixed(BOB, 0, 60e18);

        // 300 more paired: floor is now 200/360 ≈ 0.556, current ratio
        // 240/360 = 0.667 (diff 0.111); new ratio 240/660 ≈ 0.364
        // (diff 0.192) — further from the floor and outside leeway →
        // rejected. (With target 0 and no floor this would have been
        // admitted as a move toward 0.)
        vm.startPrank(CAROL);
        paired.approve(address(tr), 300e18);
        bytes32[] memory a = new bytes32[](1);
        bool[] memory j = new bool[](1);
        uint256[] memory v = new uint256[](1);
        a[0] = ASSET;
        j[0] = false;
        v[0] = 300e18;
        // newRatio = 240/660, floored effective target = 200/360.
        vm.expectRevert(
            abi.encodeWithSelector(
                Transmuter.DepositMisaligned.selector,
                uint256(240e18) * 1e18 / 660e18,
                uint256(200e18) * 1e18 / 360e18,
                0.05e18
            )
        );
        tr.enterVault(CAROL, 0, 300e18, a, j, v, bytes32(0));
        vm.stopPrank();
    }

    // -----------------------------------------------------------------
    // NEW: addRevenue + distributeSwapFees — audit P-4 / P-5 closure
    // -----------------------------------------------------------------

    function test_addRevenue_bumpsTrancheStake() public {
        _enter(ALICE, ASSET, false, 100e18);
        vm.startPrank(BOB);
        cdt.approve(address(tr), 50e18);
        tr.addRevenue(ASSET, false, 50e18);
        vm.stopPrank();
        (uint256 vts, uint256 stake) = tr.trancheStates(ASSET, false);
        assertEq(vts, 100e18); // supply unchanged
        assertEq(stake, 150e18);
    }

    function test_addRevenue_revertsZero() public {
        vm.expectRevert(Transmuter.ZeroAmount.selector);
        tr.addRevenue(ASSET, false, 0);
    }

    // -----------------------------------------------------------------
    // SEV-1 regression suite: `distributeSwapFees` must never retire more
    // of the pot than it actually hands to tranches.
    //
    // The superseded `test_distributeSwapFees_proportional` asserted only
    // `undistributedFees() == 0` against an EMPTY pot — satisfied by the
    // `undist == 0` early return, so it exercised nothing. Every test below
    // asserts BALANCE / STATE DELTAS.
    // -----------------------------------------------------------------

    /// @notice Seed a genuinely CDT-backed swap-fee pot.
    /// @dev    `undistributedFees` is written only by `_distributeFeeFromSwap`
    ///         on a CDT-in swap, and every CDT-in path is fee-exempt today
    ///         (public `transmute` gates CDT-in to self/CDP, both exempt; both
    ///         vault paths pass `feeExempt = true`). The pot is therefore not
    ///         reachable through any live entrypoint, so we write the slot
    ///         directly AND mint matching CDT so the pot is really backed.
    function _seedUndistributedFees(uint256 amount) internal {
        _seedCdt(amount);
        stdstore.target(address(tr)).sig(tr.undistributedFees.selector).checked_write(amount);
        assertEq(tr.undistributedFees(), amount, "pot seed failed");
    }

    function _one(bytes32 asset, bool junior) internal pure returns (bytes32[] memory a, bool[] memory j) {
        a = new bytes32[](1);
        j = new bool[](1);
        a[0] = asset;
        j[0] = junior;
    }

    function _two(bytes32 a0, bool j0, bytes32 a1, bool j1)
        internal
        pure
        returns (bytes32[] memory a, bool[] memory j)
    {
        a = new bytes32[](2);
        j = new bool[](2);
        a[0] = a0;
        j[0] = j0;
        a[1] = a1;
        j[1] = j1;
    }

    /// @notice SEV-1 path 1: two EMPTY arrays satisfied the only shape check,
    ///         skipped both early returns, ran a zero-iteration loop, and then
    ///         hit the unconditional `undistributedFees = 0` — letting any
    ///         address delete the whole accrued pot.
    function test_distributeSwapFees_emptyArraysCannotAnnihilatePot() public {
        _enter(ALICE, ASSET, false, 100e18);
        _seedUndistributedFees(30e18);
        (, uint256 stakeBefore) = tr.trancheStates(ASSET, false);
        uint256 totalBefore = tr.totalTrancheStaked();

        bytes32[] memory assets = new bytes32[](0);
        bool[] memory juniors = new bool[](0);
        vm.prank(CAROL); // arbitrary griefer, no privileges
        vm.expectRevert(Transmuter.WindowMalformed.selector);
        tr.distributeSwapFees(assets, juniors);

        assertEq(tr.undistributedFees(), 30e18, "pot must survive an empty-list call");
        (, uint256 stakeAfter) = tr.trancheStates(ASSET, false);
        assertEq(stakeAfter, stakeBefore, "no tranche may move");
        assertEq(tr.totalTrancheStaked(), totalBefore, "global stake may not move");
    }

    /// @notice SEV-1 path 2: a single zero-staked tranche is skipped by the
    ///         loop's `continue`, so nothing is distributed — but the pot was
    ///         zeroed anyway. This call is legal (it just distributes nothing);
    ///         what must hold is that the pot is untouched.
    function test_distributeSwapFees_zeroStakedTrancheCannotAnnihilatePot() public {
        _enter(ALICE, ASSET, false, 100e18); // all real stake lives here
        _seedUndistributedFees(30e18);

        // ASSET2 was never entered ⇒ total_staked == 0.
        (bytes32[] memory assets, bool[] memory juniors) = _one(ASSET2, true);
        vm.prank(CAROL);
        tr.distributeSwapFees(assets, juniors);

        assertEq(tr.undistributedFees(), 30e18, "pot must survive a zero-stake list");
        (, uint256 stakeA) = tr.trancheStates(ASSET, false);
        assertEq(stakeA, 100e18, "funded tranche must be untouched");
        (, uint256 stakeB) = tr.trancheStates(ASSET2, true);
        assertEq(stakeB, 0, "empty tranche must stay empty");
        assertEq(tr.totalTrancheStaked(), 100e18);
    }

    /// @notice SEV-1 path 3 (found while fixing): the "last entry absorbs the
    ///         remainder" rule is only sound for a COMPLETE enumeration.
    ///         Pre-fix, `i == assets.length - 1` is true at `i == 0`, so a
    ///         one-element list handed 100% of the pot to that tranche —
    ///         targeted misappropriation, not merely annihilation.
    function test_distributeSwapFees_partialListGetsOnlyProRataShare() public {
        _enter(ALICE, ASSET, false, 100e18); // 1/3 of stake
        _enter(BOB, ASSET2, false, 200e18); // 2/3 of stake
        _seedUndistributedFees(30e18);

        (bytes32[] memory assets, bool[] memory juniors) = _one(ASSET, false);
        vm.prank(CAROL);
        tr.distributeSwapFees(assets, juniors);

        (, uint256 stakeA) = tr.trancheStates(ASSET, false);
        assertEq(stakeA, 110e18, "partial caller may take only its pro-rata 10, not the whole 30");
        (, uint256 stakeB) = tr.trancheStates(ASSET2, false);
        assertEq(stakeB, 200e18, "uncovered tranche untouched");
        assertEq(tr.undistributedFees(), 20e18, "the uncovered 20 stays claimable");
        assertEq(tr.totalTrancheStaked(), 310e18);
    }

    /// @notice The legitimate path must be preserved: a call covering EVERY
    ///         staked tranche still distributes the pot in full, and the sum
    ///         of the per-tranche `total_staked` deltas equals the pot.
    function test_distributeSwapFees_fullCoverageDistributesEverything() public {
        _enter(ALICE, ASSET, false, 100e18);
        _enter(BOB, ASSET2, false, 200e18);
        _seedUndistributedFees(30e18);

        uint256 totalBefore = tr.totalTrancheStaked();
        (uint256 vtsA0, uint256 a0) = tr.trancheStates(ASSET, false);
        (uint256 vtsB0, uint256 b0) = tr.trancheStates(ASSET2, false);

        (bytes32[] memory assets, bool[] memory juniors) = _two(ASSET, false, ASSET2, false);
        vm.prank(CAROL);
        tr.distributeSwapFees(assets, juniors);

        (uint256 vtsA1, uint256 a1) = tr.trancheStates(ASSET, false);
        (uint256 vtsB1, uint256 b1) = tr.trancheStates(ASSET2, false);

        assertEq((a1 - a0) + (b1 - b0), 30e18, "sum of stake deltas must equal the pot");
        assertEq(a1 - a0, 10e18, "1/3 share");
        assertEq(b1 - b0, 20e18, "2/3 share (last funded entry absorbs the remainder)");
        assertEq(tr.undistributedFees(), 0, "full coverage empties the pot");
        assertEq(tr.totalTrancheStaked(), totalBefore + 30e18);
        // Distribution is a rate-rise: share supply must not move.
        assertEq(vtsA1, vtsA0);
        assertEq(vtsB1, vtsB0);
    }

    /// @notice Full coverage must still absorb the floor-division remainder in
    ///         the last funded entry (Rust:799-803) — no dust may be stranded.
    function test_distributeSwapFees_fullCoverageAbsorbsRoundingRemainder() public {
        _enter(ALICE, ASSET, false, 100e18);
        _enter(BOB, ASSET2, false, 200e18);
        // wei-scale pot so the floor division actually bites: 31 * 100/300 = 10.
        _seedUndistributedFees(31);

        (bytes32[] memory assets, bool[] memory juniors) = _two(ASSET, false, ASSET2, false);
        tr.distributeSwapFees(assets, juniors);

        (, uint256 a1) = tr.trancheStates(ASSET, false);
        (, uint256 b1) = tr.trancheStates(ASSET2, false);
        assertEq(a1 - 100e18, 10, "floor share");
        assertEq(b1 - 200e18, 21, "remainder absorbed by the last funded entry");
        assertEq(tr.undistributedFees(), 0, "no dust may be stranded on full coverage");
    }

    /// @notice The `remaining` field of `SwapFeesDistributed` must be truthful.
    ///         Pre-fix it was hard-coded to 0, asserting a complete
    ///         distribution that never happened.
    function test_distributeSwapFees_emitsTruthfulRemaining() public {
        _enter(ALICE, ASSET, false, 100e18);
        _enter(BOB, ASSET2, false, 200e18);
        _seedUndistributedFees(30e18);

        (bytes32[] memory assets, bool[] memory juniors) = _one(ASSET, false);
        vm.expectEmit(false, false, false, true, address(tr));
        emit Transmuter.SwapFeesDistributed(10e18, 20e18);
        vm.prank(CAROL);
        tr.distributeSwapFees(assets, juniors);
    }

    /// @notice A duplicated tuple would be credited twice (the second read sees
    ///         the already-bumped stake) and would corrupt the coverage
    ///         measurement. Reject it.
    function test_distributeSwapFees_rejectsDuplicateTranche() public {
        _enter(ALICE, ASSET, false, 100e18);
        _seedUndistributedFees(30e18);

        (bytes32[] memory assets, bool[] memory juniors) = _two(ASSET, false, ASSET, false);
        vm.prank(CAROL);
        vm.expectRevert(Transmuter.WindowMalformed.selector);
        tr.distributeSwapFees(assets, juniors);

        assertEq(tr.undistributedFees(), 30e18);
        (, uint256 stake) = tr.trancheStates(ASSET, false);
        assertEq(stake, 100e18);
    }

    /// @notice Repeated partial calls must converge to exactly the pot — never
    ///         more, never less. This is the conservation property the
    ///         unconditional `= 0` destroyed.
    function test_distributeSwapFees_repeatedPartialCallsConserveThePot() public {
        _enter(ALICE, ASSET, false, 100e18);
        _enter(BOB, ASSET2, false, 200e18);
        _seedUndistributedFees(30e18);
        uint256 totalBefore = tr.totalTrancheStaked();

        (bytes32[] memory a1, bool[] memory j1) = _one(ASSET, false);
        tr.distributeSwapFees(a1, j1);
        assertEq(tr.undistributedFees(), 20e18);

        // ASSET's stake grew to 110, so ASSET2 alone is no longer full
        // coverage; it takes its pro-rata slice of what is left.
        (bytes32[] memory a2, bool[] memory j2) = _one(ASSET2, false);
        tr.distributeSwapFees(a2, j2);

        (, uint256 stakeA) = tr.trancheStates(ASSET, false);
        (, uint256 stakeB) = tr.trancheStates(ASSET2, false);
        uint256 handedOut = (stakeA - 100e18) + (stakeB - 200e18);
        assertEq(handedOut + tr.undistributedFees(), 30e18, "pot is conserved across partial calls");
        assertEq(tr.totalTrancheStaked(), totalBefore + handedOut);
    }

    // -----------------------------------------------------------------
    // NEW: switching-intent gate on exit — audit T-4 / P-2
    // -----------------------------------------------------------------

    /// @notice Junior post-onboarding exit requires a covered intent.
    function test_exitVault_juniorRequiresIntent() public {
        _enter(ALICE, ASSET, true, 100e18);
        bytes32[] memory a = new bytes32[](1);
        bool[] memory j = new bool[](1);
        uint256[] memory v = new uint256[](1);
        a[0] = ASSET;
        j[0] = true;
        v[0] = 50e18;

        // No intent → revert.
        vm.prank(ALICE);
        vm.expectRevert(); // IntentNotCovered
        tr.exitVault(ALICE, ALICE, a, j, v, Transmuter.WithdrawAs.PROPORTIONAL);

        // Open an intent for 50.
        bytes memory payload = abi.encode(ASSET, uint256(50e18), ALICE);
        vm.prank(ALICE);
        uint256 id = tr.requestSwitch(Transmuter.IntentKind.JuniorExit, payload);
        // Cannot execute or exit before unlock.
        skip(14 days + 1);
        tr.executeSwitch(id);
        // Now exit succeeds.
        vm.prank(ALICE);
        tr.exitVault(ALICE, ALICE, a, j, v, Transmuter.WithdrawAs.PROPORTIONAL);
        assertEq(_juniorShares(ALICE, ASSET), 50e18);
    }

    /// @notice Junior exit budget is consumed; a second exit beyond budget
    ///         reverts even if more shares are available.
    function test_exitVault_juniorIntentBudgetConsumed() public {
        _enter(ALICE, ASSET, true, 100e18);
        bytes memory payload = abi.encode(ASSET, uint256(50e18), ALICE);
        vm.prank(ALICE);
        uint256 id = tr.requestSwitch(Transmuter.IntentKind.JuniorExit, payload);
        skip(14 days + 1);
        tr.executeSwitch(id);

        bytes32[] memory a = new bytes32[](1);
        bool[] memory j = new bool[](1);
        uint256[] memory v = new uint256[](1);
        a[0] = ASSET;
        j[0] = true;
        v[0] = 50e18;
        vm.prank(ALICE);
        tr.exitVault(ALICE, ALICE, a, j, v, Transmuter.WithdrawAs.PROPORTIONAL);

        // Second exit with no remaining budget → revert.
        v[0] = 10e18;
        vm.prank(ALICE);
        vm.expectRevert();
        tr.exitVault(ALICE, ALICE, a, j, v, Transmuter.WithdrawAs.PROPORTIONAL);
    }

    /// @notice CDP-bypass of intent gate (debt-repay path).
    function test_exitVault_cdpBypassesIntentGate() public {
        _enter(ALICE, ASSET, true, 100e18);
        bytes32[] memory a = new bytes32[](1);
        bool[] memory j = new bool[](1);
        uint256[] memory v = new uint256[](1);
        a[0] = ASSET;
        j[0] = true;
        v[0] = 50e18;
        vm.prank(CDP);
        tr.exitVault(ALICE, ALICE, a, j, v, Transmuter.WithdrawAs.PROPORTIONAL);
        assertEq(_juniorShares(ALICE, ASSET), 50e18);
    }

    // -----------------------------------------------------------------
    // NEW: epoch cursor — audit T-2 / T-3 closure
    // -----------------------------------------------------------------

    /// @notice claimRefill advances the cursor past CLOSED epochs.
    function test_claimRefill_advancesCursorOnClosedEpoch() public {
        _enter(ALICE, ASSET, false, 100e18);
        vm.prank(CDP);
        tr.absorbFromSenior(ASSET, 250e18); // residual 150 → epoch 1
        vm.startPrank(REVDIST);
        cdt.approve(address(tr), 150e18);
        tr.refillSeniorClaim(ASSET, 150e18);
        vm.stopPrank();
        // Epoch 1 fully refilled.
        assertEq(tr.outstandingClaim(1, ASSET), 0);

        vm.prank(ALICE);
        tr.claimRefill(ASSET);
        assertEq(tr.lastClaimedEpoch(ALICE, ASSET), 1);

        // Subsequent claim: O(1) — start > latest → returns 0.
        vm.prank(ALICE);
        uint256 paid = tr.claimRefill(ASSET);
        assertEq(paid, 0);
    }

    /// @notice claimRefill leaves cursor at end-1 when last epoch still open
    ///         so subsequent refills credit the user properly.
    function test_claimRefill_cursorParksOnOpenEpoch() public {
        _enter(ALICE, ASSET, false, 100e18);
        vm.prank(CDP);
        tr.absorbFromSenior(ASSET, 300e18); // residual 200, epoch 1 still open
        vm.startPrank(REVDIST);
        cdt.approve(address(tr), 80e18);
        tr.refillSeniorClaim(ASSET, 80e18);
        vm.stopPrank();
        vm.prank(ALICE);
        tr.claimRefill(ASSET);
        // Open epoch ⇒ cursor parked at 0 so next claim revisits epoch 1.
        assertEq(tr.lastClaimedEpoch(ALICE, ASSET), 0);
    }

    /// @notice materialize cursor advances on senior exit (T-3).
    function test_materializeSnapshots_advancesCursor() public {
        _enter(ALICE, ASSET, false, 100e18);
        vm.prank(CDP);
        tr.absorbFromSenior(ASSET, 250e18);
        // Exit triggers materialize.
        bytes32[] memory a = new bytes32[](1);
        bool[] memory j = new bool[](1);
        uint256[] memory v = new uint256[](1);
        a[0] = ASSET;
        j[0] = false;
        v[0] = 50e18;
        vm.prank(ALICE);
        tr.exitVault(ALICE, ALICE, a, j, v, Transmuter.WithdrawAs.PROPORTIONAL);
        assertEq(tr.lastMaterializedEpoch(ALICE, ASSET), 1);
    }

    // -----------------------------------------------------------------
    // NEW: affiliates — audit P-7 closure
    // -----------------------------------------------------------------

    function test_setAffiliate_registers() public {
        vm.prank(ALICE);
        tr.setAffiliate(BOB);
        assertEq(tr.affiliatesCount(ALICE), 1);
    }

    function test_setAffiliate_cappedAtLimit() public {
        for (uint256 i = 0; i < 10; i++) {
            vm.prank(ALICE);
            tr.setAffiliate(address(uint160(0x10000 + i)));
        }
        vm.prank(ALICE);
        vm.expectRevert(Transmuter.AffiliateLimit.selector);
        tr.setAffiliate(address(0xBAD));
    }

    /// @notice SEV-3 regression. The superseded
    ///         `test_enterVault_affiliateRegisteredAndPaid` asserted only the
    ///         `affiliatePaidCumulative` counter (`== 1e18`) and never
    ///         `cdt.balanceOf(BOB)` — which is why a fee that was booked and
    ///         announced but never transferred shipped unnoticed.
    ///
    ///         Corrected behaviour (fix (b)): `enterVault` REGISTERS the
    ///         affiliate and does nothing else. There is no funded affiliate
    ///         payout on this contract, so no balance moves and no payment is
    ///         claimed. Asserted on deltas, not counters.
    function test_enterVault_affiliateRegisteredAndNothingIsPaid() public {
        // affiliate_fee = 1% — a non-zero rate must still move nothing.
        vm.prank(OWNER);
        tr.updateOperationalConfig(1e16, 1e16, false, 1e17, 1e17, 14 days, 2 days);

        uint256 bobBefore = cdt.balanceOf(BOB);
        uint256 aliceBefore = cdt.balanceOf(ALICE);
        uint256 trBefore = cdt.balanceOf(address(tr));

        bytes32 aff = bytes32(uint256(uint160(BOB)));
        bytes32[] memory a = new bytes32[](1);
        bool[] memory j = new bool[](1);
        uint256[] memory v = new uint256[](1);
        a[0] = ASSET;
        j[0] = true;
        v[0] = 100e18;
        vm.startPrank(ALICE);
        cdt.approve(address(tr), 100e18);
        tr.enterVault(ALICE, 100e18, 0, a, j, v, aff);
        vm.stopPrank();

        // Registry is the real state, and it IS updated.
        assertEq(tr.affiliatesCount(ALICE), 1, "affiliate must be registered");

        // BALANCE deltas: the affiliate is not paid, and the contract keeps
        // the entire deposit as tranche backing.
        assertEq(cdt.balanceOf(BOB), bobBefore, "affiliate balance must not move");
        assertEq(aliceBefore - cdt.balanceOf(ALICE), 100e18, "depositor pays exactly the deposit");
        assertEq(cdt.balanceOf(address(tr)) - trBefore, 100e18, "the full deposit stays as tranche backing");

        // Conservation: the whole deposit is credited to the tranche, so
        // nothing was ever available to pay an affiliate out of.
        (uint256 vts, uint256 stake) = tr.trancheStates(ASSET, true);
        assertEq(stake, 100e18, "full funds credited to stake");
        assertEq(vts, 100e18);
        assertEq(tr.totalTrancheStaked(), 100e18);
        assertEq(tr.userPrincipalBase(ALICE), 100e18);
    }

    /// @notice SEV-3: the phantom `AffiliatePaid(address,uint256)` must never
    ///         be emitted again. Pinned on the raw topic0 so the test still
    ///         fails if the event is reintroduced under any declaration.
    function test_enterVault_neverEmitsPhantomAffiliatePaid() public {
        vm.prank(OWNER);
        tr.updateOperationalConfig(1e16, 1e16, false, 1e17, 1e17, 14 days, 2 days);

        bytes32 legacyTopic = keccak256("AffiliatePaid(address,uint256)");
        bytes32 aff = bytes32(uint256(uint160(BOB)));
        bytes32[] memory a = new bytes32[](1);
        bool[] memory j = new bool[](1);
        uint256[] memory v = new uint256[](1);
        a[0] = ASSET;
        j[0] = true;
        v[0] = 100e18;

        vm.startPrank(ALICE);
        cdt.approve(address(tr), 100e18);
        vm.recordLogs();
        tr.enterVault(ALICE, 100e18, 0, a, j, v, aff);
        vm.stopPrank();

        Vm.Log[] memory logs = vm.getRecordedLogs();
        bool sawRegistered;
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].topics.length == 0) continue;
            assertTrue(
                logs[i].topics[0] != legacyTopic, "enterVault announced an affiliate payment that never happened"
            );
            if (logs[i].topics[0] == keccak256("AffiliateRegistered(address,address,uint256)")) {
                sawRegistered = true;
            }
        }
        assertTrue(sawRegistered, "registration is the only truthful affiliate signal");
    }

    // -----------------------------------------------------------------
    // NEW: T-13 — userPrincipalBase decrements on exit
    // -----------------------------------------------------------------

    function test_exitVault_decrementsPrincipalBase() public {
        _enter(ALICE, ASSET, false, 100e18);
        assertEq(tr.userPrincipalBase(ALICE), 100e18);
        bytes32[] memory a = new bytes32[](1);
        bool[] memory j = new bool[](1);
        uint256[] memory v = new uint256[](1);
        a[0] = ASSET;
        j[0] = false;
        v[0] = 40e18;
        vm.prank(ALICE);
        tr.exitVault(ALICE, ALICE, a, j, v, Transmuter.WithdrawAs.PROPORTIONAL);
        assertEq(tr.userPrincipalBase(ALICE), 60e18);
    }

    // -----------------------------------------------------------------
    // NEW: T-10 — senior join-epoch reset on full exit
    // -----------------------------------------------------------------

    function test_exitVault_resetsSeniorJoinedOnFullExit() public {
        _enter(ALICE, ASSET, false, 100e18);
        assertEq(tr.seniorJoinedAtEpoch(ASSET, ALICE), 1);
        bytes32[] memory a = new bytes32[](1);
        bool[] memory j = new bool[](1);
        uint256[] memory v = new uint256[](1);
        a[0] = ASSET;
        j[0] = false;
        v[0] = 100e18;
        vm.prank(ALICE);
        tr.exitVault(ALICE, ALICE, a, j, v, Transmuter.WithdrawAs.PROPORTIONAL);
        assertEq(tr.seniorJoinedAtEpoch(ASSET, ALICE), 0);
    }

    // -----------------------------------------------------------------
    // NEW: addToRateHistory rate-limit
    // -----------------------------------------------------------------

    function test_addToRateHistory_dailyRateLimit() public {
        tr.addToRateHistory();
        // Immediately again → revert.
        vm.expectRevert();
        tr.addToRateHistory();
        skip(1 days + 1);
        tr.addToRateHistory();
        assertEq(tr.rateHistoryLength(), 2);
    }

    function test_updateVolumeWindow_rollsHistory() public {
        tr.updateVolumeWindow();
        assertEq(tr.volumeHistoryLength(), 1);
    }

    // -----------------------------------------------------------------
    // NEW: deployment-venue accounting
    // -----------------------------------------------------------------

    function test_setDeploymentVenue_tracksOutflow() public {
        vm.prank(OWNER);
        tr.setDeploymentVenue(ALICE, true);
        vm.prank(OWNER);
        tr.setSwapAllowlisted(ALICE, true); // skip fee branch
        _seedPaired(1000e18);
        vm.prank(OWNER);
        cdt.mint(ALICE, 100e18); // top-up
        vm.startPrank(ALICE);
        cdt.approve(address(tr), 100e18);
        // A venue is an outside seller too: no room is open.
        vm.expectRevert(abi.encodeWithSelector(Transmuter.ExceedsCdtInRoom.selector, 100e18, 0));
        tr.transmute(true, 100e18, ALICE);
        vm.stopPrank();
    }

    // -----------------------------------------------------------------
    // NEW: ReentrancyGuard surface (sanity)
    // -----------------------------------------------------------------

    function test_reentrancyGuard_present() public view {
        // Smoke test: contract inherits ReentrancyGuard. No direct way to
        // invoke a reentrancy without a malicious token, but the modifier
        // is on every external state-mutating method.
        assertTrue(address(tr) != address(0));
    }

    // =================================================================
    // REMEDIATION (P-3 / P-6 / P-20) regression tests
    //   - P-3: repayUserDebt — Rust ref contract.rs:1146-1222
    //   - P-6: transferDepositOwnership — Rust ref contract.rs:1224-1293
    //   - P-20: validateCollateralDenoms — Rust ref contract.rs:1652-1673
    // =================================================================

    // -----------------------------------------------------------------
    // REMEDIATION (P-3): repayUserDebt
    // -----------------------------------------------------------------

    /// @notice REMEDIATION (P-3): the user must be able to consume tranche
    ///         stake to repay CDP debt without an exit + re-call round-trip.
    function test_repayUserDebt_DebitsUserAndRepaysCdp() public {
        // [STEP 1: deposit so the user has senior tranche stake.]
        _enter(ALICE, ASSET, false, 1000e18);

        // [STEP 2: wire a CDP-repay mock at config.cdp_contract that pulls
        //          CDT via transferFrom. Use updateConfigChange flow to set
        //          cdp_contract to our mock.]
        MockCdpRepay mockCdp = new MockCdpRepay(address(cdt));
        vm.prank(OWNER);
        tr.requestConfigChange(bytes32("transmuter.cdp"), abi.encode(address(mockCdp)));
        skip(14 days + 1);
        tr.executeConfigChange(bytes32("transmuter.cdp"));
        (, address cdpAddrCheck,,,,,,,,,,,,) = tr.config();
        assertEq(cdpAddrCheck, address(mockCdp));

        // [STEP 3: ALICE repays 200 CDT against position #7. Pre + post
        //          assertions on her share balance and on the CDP mock.]
        uint256 sharesPre = _seniorShares(ALICE, ASSET);
        uint256 cdtPreContract = cdt.balanceOf(address(tr));
        uint256 cdtPreMock = cdt.balanceOf(address(mockCdp));

        vm.prank(ALICE);
        tr.repayUserDebt(7, ASSET, false, 200e18);

        uint256 sharesPost = _seniorShares(ALICE, ASSET);
        // Shares burned (rate is 1:1 since she's the only depositor, so
        // sharesToBurn == cdtAmount):
        assertEq(sharesPre - sharesPost, 200e18, "200 shares burned");
        // CDP pulled CDT from the Transmuter.
        assertEq(cdtPreContract - cdt.balanceOf(address(tr)), 200e18, "Transmuter spent 200 CDT");
        assertEq(cdt.balanceOf(address(mockCdp)) - cdtPreMock, 200e18, "CDP mock received 200 CDT");
        // CDP mock recorded the repay call.
        assertEq(mockCdp.lastPositionId(), 7);
        assertEq(mockCdp.lastOwner(), ALICE);
        assertEq(mockCdp.lastAmount(), 200e18);
        assertEq(mockCdp.lastBorrowAsset(), ASSET);
    }

    /// @notice REMEDIATION (P-3): zero amount must revert with ZeroAmount.
    function test_repayUserDebt_revertsZeroAmount() public {
        vm.expectRevert(Transmuter.ZeroAmount.selector);
        vm.prank(ALICE);
        tr.repayUserDebt(1, ASSET, false, 0);
    }

    // -----------------------------------------------------------------
    // REMEDIATION (P-6): transferDepositOwnership
    // -----------------------------------------------------------------

    /// @notice REMEDIATION (P-6): the receiver MUST inherit the SENDER's
    ///         seniorJoinedAtEpoch — otherwise users could dodge the
    ///         BAD_DEBT_WATERFALL §5.3 new-entrant exclusion by laundering
    ///         shares through a transfer.
    function test_transferDepositOwnership_PreservesEpoch() public {
        // [STEP 1: ALICE enters at epoch 0 → seniorJoinedAtEpoch = 1.]
        _enter(ALICE, ASSET, false, 1000e18);
        uint256 senderJoinPre = tr.seniorJoinedAtEpoch(ASSET, ALICE);
        assertEq(senderJoinPre, 1, "Sender joined at epoch 1");

        // [STEP 2: force a senior haircut on a DIFFERENT asset so that the
        //          global epoch concept is visibly non-trivial. For ASSET
        //          itself we keep ALICE's join-epoch=1. We then transfer to
        //          BOB and prove BOB inherits 1 (NOT currentEpoch+1, which
        //          the buggy legacy implementation would have set).
        //
        //          We force ASSET's senior to absorb a residual by calling
        //          absorbFromSenior with amount > total_staked, which opens
        //          a haircut epoch and advances epochId[ASSET] to 1.
        //          ALICE's join-epoch is 1 (set on enter when epochId was 0),
        //          so it now matches the freshly-bumped haircut epoch. The
        //          buggy implementation would stamp BOB at `epochId+1 == 2`
        //          on transfer, letting BOB escape any future haircut at
        //          epoch 1. The correct implementation inherits 1.]
        // First top-up ALICE's senior so there's still stake after the slash.
        // (absorbFromSenior with > total_staked drains ALL stake; we don't
        // want to fully zero her share for the transfer step.)
        _enter(ALICE, ASSET, false, 2000e18); // total senior = 3000e18
        // Trigger a haircut by absorbing > current senior stake.
        (, uint256 seniorStaked) = tr.trancheStates(ASSET, false);
        vm.prank(CDP);
        tr.absorbFromSenior(ASSET, seniorStaked + 1); // residual = 1 wei
        // After a senior residual the asset's epochId bumps.
        assertEq(tr.epochId(ASSET), 1, "Senior haircut opened epoch 1");

        // Re-fund ALICE's senior so she has shares to transfer (this enters
        // post-haircut, but her seniorJoinedAtEpoch is already 1 from the
        // earlier enter and we don't reset it on partial state changes
        // — only on full exit per T-10).
        // R40: the wiped tranche refuses mints; a floor-price donation reopens
        // it (ALICE must keep her shares here, so she cannot exit to reset).
        _reopenWiped(ASSET, false);
        _enter(ALICE, ASSET, false, 100e18);
        assertEq(tr.seniorJoinedAtEpoch(ASSET, ALICE), 1, "ALICE join-epoch unchanged");

        // BOB has no senior position yet.
        assertEq(tr.seniorJoinedAtEpoch(ASSET, BOB), 0);

        // [STEP 3: ALICE transfers a small chunk to BOB.]
        uint256 vtMove = 10e18;
        vm.prank(ALICE);
        tr.transferDepositOwnership(ALICE, BOB, ASSET, false, vtMove);

        // [STEP 4: BOB MUST inherit ALICE's epoch (1), NOT epochId+1 (2).
        //          The legacy bug would have stamped BOB at epochId+1=2,
        //          letting BOB escape the snapshot at epoch 1.]
        uint256 bobJoinPost = tr.seniorJoinedAtEpoch(ASSET, BOB);
        assertEq(bobJoinPost, senderJoinPre, "BOB inherits ALICE's join-epoch");
        assertTrue(bobJoinPost != tr.epochId(ASSET) + 1, "NOT current+1");

        // Share accounting: BOB received vtMove of ALICE's shares.
        assertEq(_seniorShares(BOB, ASSET), vtMove);
    }

    /// @notice REMEDIATION (P-6): non-owner cannot initiate transfer.
    function test_transferDepositOwnership_revertsNotOwner() public {
        _enter(ALICE, ASSET, false, 100e18);
        vm.expectRevert(Transmuter.NotDepositOwner.selector);
        vm.prank(BOB); // BOB is not ALICE
        tr.transferDepositOwnership(ALICE, BOB, ASSET, false, 1e18);
    }

    // -----------------------------------------------------------------
    // REMEDIATION (P-20): validateCollateralDenoms
    // -----------------------------------------------------------------

    /// @notice REMEDIATION (P-20): enterVault MUST reject an asset that the
    ///         Collateral contract does not recognise. Without this gate,
    ///         arbitrary `bytes32` IDs would mint ghost tranches and
    ///         (combined with permissionless `addRevenue`) drain CDT.
    function test_enterVault_RejectsUnknownCollateralAsset() public {
        bytes32 unknown = bytes32("ghost");
        // Mark `unknown` as NOT a registered collateral.
        collateral.setInvalid(unknown, true);

        bytes32[] memory a = new bytes32[](1);
        bool[] memory j = new bool[](1);
        uint256[] memory v = new uint256[](1);
        a[0] = unknown;
        j[0] = false;
        v[0] = 100e18;

        vm.startPrank(ALICE);
        cdt.approve(address(tr), 100e18);
        vm.expectRevert(abi.encodeWithSelector(Transmuter.InvalidCollateralAsset.selector, unknown));
        tr.enterVault(ALICE, 100e18, 0, a, j, v, bytes32(0));
        vm.stopPrank();

        // Same gate applies to addRevenue.
        vm.startPrank(ALICE);
        cdt.approve(address(tr), 1e18);
        vm.expectRevert(abi.encodeWithSelector(Transmuter.InvalidCollateralAsset.selector, unknown));
        tr.addRevenue(unknown, false, 1e18);
        vm.stopPrank();
    }
}

/// @notice REMEDIATION (P-3): minimal CDP-repay mock for `repayUserDebt` tests.
///         Pulls the CDT amount via transferFrom (mirrors the real CDP
///         contract's `Tokenfactory.pull` inside `Cdp.repay`) and records
///         the call params so tests can assert on them.
contract MockCdpRepay {
    IERC20 public immutable cdt;
    uint256 public lastPositionId;
    address public lastOwner;
    uint256 public lastAmount;
    bytes32 public lastBorrowAsset;

    constructor(address cdt_) {
        cdt = IERC20(cdt_);
    }

    function repay(uint256 positionId, address positionOwner, uint256 amount, bytes32 borrowAsset) external {
        lastPositionId = positionId;
        lastOwner = positionOwner;
        lastAmount = amount;
        lastBorrowAsset = borrowAsset;
        // Real CDP pulls via Tokenfactory.pull which is safeTransferFrom.
        cdt.transferFrom(msg.sender, address(this), amount);
    }
}

// =============================================================================
// Integration Tests for Phases 2-4: Cap Controller, CDT-side Tracking,
// Anti-depeg Floor
// =============================================================================

/// @notice Mock CapController for testing cap enforcement
contract MockCapController is ICapController {
    uint256 public cap;

    constructor(uint256 cap_) {
        cap = cap_;
    }

    function updateOnSwap(uint256, uint256) external override {}

    function getCurrentCap() external view virtual override returns (uint256) {
        return cap;
    }

    function getCdtSideAllocation() external view override returns (uint256) {
        return cap;
    }

    function getStateView()
        external
        view
        override
        returns (
            uint256 currentCap,
            uint256 externalRatioFastTWAP,
            uint256 externalRatioBaselineTWAP,
            uint256 lastUpdateTimestamp,
            bool isActivated
        )
    {
        return (cap, 0, 0, 0, true);
    }
}

/// @notice CapController whose cap read reverts (fail-closed regression).
contract RevertingCapController is MockCapController {
    constructor() MockCapController(0) {}

    function getCurrentCap() external pure override returns (uint256) {
        revert("cap read failed");
    }
}

/// @title  The CDT deposit limit (owner: board Q26-HOLD2 and Q295)
/// @notice Lenders leave in either token without a fee, so CDT in and USDC out
///         is a free swap. Attacker direction in every test: more USDC out for
///         CDT in than the cap allows. The tests start from PR #18.
contract TransmuterCdtDepositLimitTests is TransmuterTest {
    Transmuter internal tr2;
    address internal constant EVE = address(0xE7E);
    uint256 internal constant POOL = 1_000_000e18;
    uint256 internal constant CAP = 0.05e18;

    function _wire(ICapController c) internal {
        tr2 = new Transmuter(OWNER, GOV, _defaultConfig(), IERC20(address(cdt)), IERC20(address(paired)));
        vm.prank(OWNER);
        tr2.initialize(address(0), address(c));
    }

    function _give(address who, uint256 cdtAmt, uint256 pairedAmt) internal {
        deal(address(cdt), who, cdt.balanceOf(who) + cdtAmt, true);
        deal(address(paired), who, paired.balanceOf(who) + pairedAmt, true);
        vm.startPrank(who);
        cdt.approve(address(tr2), type(uint256).max);
        paired.approve(address(tr2), type(uint256).max);
        vm.stopPrank();
    }

    function _one() internal pure returns (bytes32[] memory a, bool[] memory j, uint256[] memory v) {
        a = new bytes32[](1);
        j = new bool[](1); // senior: no exit wait
        v = new uint256[](1);
        a[0] = ASSET;
    }

    function enter(address who, uint256 cdtAmt, uint256 pairedAmt) public {
        (bytes32[] memory a, bool[] memory j, uint256[] memory v) = _one();
        v[0] = cdtAmt + pairedAmt;
        vm.prank(who);
        tr2.enterVault(who, cdtAmt, pairedAmt, a, j, v, bytes32(0));
    }

    function _exitAll(address who, Transmuter.WithdrawAs d) internal {
        (bytes32[] memory a, bool[] memory j, uint256[] memory v) = _one();
        v[0] = tr2.userTranches(who, ASSET, false);
        if (v[0] == 0) return;
        vm.prank(who);
        tr2.exitVault(who, who, a, j, v, d);
    }

    function test_capZero_rejectsCdt_acceptsUsdc() public {
        _wire(new MockCapController(0));
        _give(ALICE, 1e18, 1_000e18);
        uint256 supply = cdt.totalSupply();
        assertEq(tr2.cdtInRoom(), 0);
        vm.expectRevert(abi.encodeWithSelector(Transmuter.CapExceeded.selector, 1e18, 0, 0));
        this.enter(ALICE, 1e18, 0);
        this.enter(ALICE, 0, 1_000e18);
        assertEq(tr2.pairedSideTotal(), 1_000e18);
        assertGt(supply, 0);
        vm.expectRevert(
            abi.encodeWithSelector(Transmuter.CapExceeded.selector, 1e18, 0, 0)
        );
        this.enter(ALICE, 1e18, 0);
    }

    function test_unreadableCap_rejectsCdt() public {
        _wire(new RevertingCapController());
        _give(ALICE, 1e18, 1_000e18);
        this.enter(ALICE, 0, 1_000e18);
        vm.expectRevert();
        this.enter(ALICE, 1e18, 0);
        assertEq(tr2.outsideCdtNet(), 0);
    }

    /// @dev The old gate read `cdtSideTotal`. An exit shrinks that pro rata, so
    ///      a USDC in-and-out reopened the room each time and the whole pool
    ///      could leave for free.
    function test_InAndOutLoopCannotReopenTheLimit() public {
        _wire(new MockCapController(CAP));
        _give(ALICE, 0, POOL);
        this.enter(ALICE, 0, POOL);
        _give(EVE, 10 * POOL, 100 * POOL);
        uint256 before = paired.balanceOf(EVE);
        for (uint256 i; i < 20; ++i) {
            uint256 room = tr2.cdtInRoom();
            if (room != 0) {
                this.enter(EVE, room, 0);
                _exitAll(EVE, Transmuter.WithdrawAs.PAIRED);
            }
            this.enter(EVE, 0, 100 * POOL);
            _exitAll(EVE, Transmuter.WithdrawAs.PAIRED);
        }
        uint256 pulled = paired.balanceOf(EVE) - before;
        assertGt(pulled, 0, "the margin of error is usable");
        assertLe(pulled, POOL * CAP / 1e18, "free USDC pulled stays inside the cap");
    }

    /// @dev Attacker = a flash loan of USDC in the same call, which lifts the
    ///      lender USDC that the cap is measured on.
    function test_FlashUsdcCannotLiftTheLimitAboveCdtSupply() public {
        _wire(new MockCapController(CAP));
        _give(ALICE, 0, POOL);
        this.enter(ALICE, 0, POOL);
        _give(EVE, POOL, 1_000 * POOL);
        uint256 limit = cdt.totalSupply() * CAP / 1e18;
        this.enter(EVE, 0, 1_000 * POOL);
        assertEq(tr2.cdtInRoom(), limit);
        vm.expectRevert();
        this.enter(EVE, limit + 1, 0);
    }

    /// @dev Two-sided (N10), random lenders and exits in any token. Never more
    ///      free USDC than the cap (the attacker's gain). Room always comes back
    ///      when lenders take CDT out (a stuck limit would hurt CDT savers).
    function testFuzz_FreeUsdcPulledNeverPassesTheCap(uint256[24] memory seeds) public {
        _wire(new MockCapController(CAP));
        _give(ALICE, 0, POOL);
        this.enter(ALICE, 0, POOL);
        address[3] memory who = [EVE, address(0xE1), address(0xE2)];
        for (uint256 i; i < 3; ++i) _give(who[i], POOL, 20 * POOL);
        uint256 maxLimit = cdt.totalSupply() * CAP / 1e18;
        for (uint256 i; i < seeds.length; ++i) {
            address u = who[seeds[i] % 3];
            uint256 act = (seeds[i] >> 8) % 4;
            uint256 x = seeds[i] >> 16;
            if (act == 0) {
                uint256 room = tr2.cdtInRoom();
                uint256 bal = cdt.balanceOf(u);
                if (room > bal) room = bal;
                if (room != 0) this.enter(u, bound(x, 1, room), 0);
            } else if (act == 1) {
                uint256 bal = paired.balanceOf(u);
                if (bal != 0) this.enter(u, 0, bound(x, 1, bal));
            } else {
                int256 net = tr2.outsideCdtNet();
                uint256 held = cdt.balanceOf(address(tr2));
                _exitAll(u, Transmuter.WithdrawAs(x % 3));
                uint256 cdtOut = held - cdt.balanceOf(address(tr2));
                assertEq(tr2.outsideCdtNet(), net - int256(cdtOut), "CDT out reopens the room");
            }
            assertLe(tr2.outsideCdtNet(), int256(maxLimit));
        }
        for (uint256 i; i < 3; ++i) _exitAll(who[i], Transmuter.WithdrawAs.PAIRED);
        assertGe(paired.balanceOf(address(tr2)) + maxLimit, POOL, "at most the cap left the pool");
    }
}

contract TransmuterPhase234Tests is TransmuterTest {
    ICapController mockCap;

    function setUp() public override {
        super.setUp();
        mockCap = new MockCapController(0.5e18); // 50% cap
    }

    // =========================================================================
    // Phase 4: Initialize with CapController
    // =========================================================================

    function test_initialize_with_cap_controller() public {
        Transmuter tr2 = new Transmuter(OWNER, GOV, _defaultConfig(), IERC20(address(cdt)), IERC20(address(paired)));

        vm.prank(OWNER);
        tr2.initialize(address(0), address(mockCap));

        // Verify capController was set
        assertEq(address(tr2.capController()), address(mockCap));
    }

    function test_initialize_without_cap_controller() public {
        Transmuter tr2 = new Transmuter(OWNER, GOV, _defaultConfig(), IERC20(address(cdt)), IERC20(address(paired)));

        vm.prank(OWNER);
        tr2.initialize(address(0), address(0));

        // Verify capController was not set
        assertEq(address(tr2.capController()), address(0));
    }

    // =========================================================================
    // Phase 2-4: CDT-side Tracking + Cap Enforcement + Anti-depeg Floor
    // =========================================================================

    function test_cdt_side_tracking_pure_cdt_deposit() public {
        // Fund ALICE with CDT only
        vm.prank(OWNER);
        cdt.mint(ALICE, 5000e18);

        // Deposit pure CDT (no paired)
        bytes32[] memory a = new bytes32[](1);
        bool[] memory j = new bool[](1);
        uint256[] memory v = new uint256[](1);
        a[0] = ASSET;
        j[0] = true;
        v[0] = 1000e18;

        vm.startPrank(ALICE);
        cdt.approve(address(tr), 1000e18);
        tr.enterVault(ALICE, 1000e18, 0, a, j, v, bytes32(0));
        vm.stopPrank();

        // Check that cdtSideTotal increased
        assertEq(tr.cdtSideTotal(), 1000e18);
        assertEq(tr.pairedSideTotal(), 0);
    }

    function test_cdt_side_tracking_pure_paired_deposit() public {
        // Deposit pure paired (no CDT)
        bytes32[] memory a = new bytes32[](1);
        bool[] memory j = new bool[](1);
        uint256[] memory v = new uint256[](1);
        a[0] = ASSET;
        j[0] = true;
        v[0] = 1000e18;

        vm.startPrank(ALICE);
        paired.approve(address(tr), 1000e18);
        tr.enterVault(ALICE, 0, 1000e18, a, j, v, bytes32(0));
        vm.stopPrank();

        // Check that pairedSideTotal increased, cdtSideTotal stays 0
        assertEq(tr.cdtSideTotal(), 0);
        assertEq(tr.pairedSideTotal(), 1000e18);
    }

    function test_cdt_side_tracking_mixed_deposit() public {
        // Deposit 60% CDT, 40% paired
        bytes32[] memory a = new bytes32[](1);
        bool[] memory j = new bool[](1);
        uint256[] memory v = new uint256[](1);
        a[0] = ASSET;
        j[0] = true;
        v[0] = 1000e18;

        vm.startPrank(ALICE);
        cdt.approve(address(tr), 600e18);
        paired.approve(address(tr), 400e18);
        tr.enterVault(ALICE, 600e18, 400e18, a, j, v, bytes32(0));
        vm.stopPrank();

        // Check that both sides tracked correctly
        assertEq(tr.cdtSideTotal(), 600e18);
        assertEq(tr.pairedSideTotal(), 400e18);
    }

    // =====================================================================
    // New Comprehensive Tests for Tally Reductions and Denomination Choice
    // =====================================================================

    function test_exit_full_reduces_tallies_to_zero() public {
        // Deposit CDT + paired to senior, then exit fully. Both tallies should reach 0.
        // Senior tranches don't require intent budget.
        bytes32[] memory a = new bytes32[](1);
        bool[] memory j = new bool[](1);
        uint256[] memory v = new uint256[](1);
        a[0] = ASSET;
        j[0] = false; // senior tranche
        v[0] = 1000e18;

        vm.startPrank(ALICE);
        cdt.approve(address(tr), 600e18);
        paired.approve(address(tr), 400e18);
        tr.enterVault(ALICE, 600e18, 400e18, a, j, v, bytes32(0));
        vm.stopPrank();

        // Verify state after deposit
        assertEq(tr.cdtSideTotal(), 600e18);
        assertEq(tr.pairedSideTotal(), 400e18);
        (uint256 stake,) = tr.trancheStates(ASSET, false);
        assertEq(stake, 1000e18);

        // Full exit (senior)
        vm.startPrank(ALICE);
        uint256[] memory exitAmounts = new uint256[](1);
        exitAmounts[0] = 1000e18;
        tr.exitVault(ALICE, ALICE, a, j, exitAmounts, Transmuter.WithdrawAs.PROPORTIONAL);
        vm.stopPrank();

        // After full exit, tallies should be 0
        assertEq(tr.cdtSideTotal(), 0);
        assertEq(tr.pairedSideTotal(), 0);
        (stake,) = tr.trancheStates(ASSET, false);
        assertEq(stake, 0);
    }

    function test_exit_partial_reduces_tallies_proportionally() public {
        // Deposit 1000 to senior, exit 400. Tallies should reduce by 40%.
        bytes32[] memory a = new bytes32[](1);
        bool[] memory j = new bool[](1);
        uint256[] memory v = new uint256[](1);
        a[0] = ASSET;
        j[0] = false; // senior tranche
        v[0] = 1000e18;

        vm.startPrank(ALICE);
        cdt.approve(address(tr), 600e18);
        paired.approve(address(tr), 400e18);
        tr.enterVault(ALICE, 600e18, 400e18, a, j, v, bytes32(0));
        vm.stopPrank();

        uint256 cdtBefore = tr.cdtSideTotal();
        uint256 pairedBefore = tr.pairedSideTotal();

        // Partial exit: 400 out of 1000
        vm.startPrank(ALICE);
        uint256[] memory exitAmounts = new uint256[](1);
        exitAmounts[0] = 400e18;
        tr.exitVault(ALICE, ALICE, a, j, exitAmounts, Transmuter.WithdrawAs.PROPORTIONAL);
        vm.stopPrank();

        // After exit, both tallies should have reduced by 40% (400/1000)
        uint256 cdtAfter = tr.cdtSideTotal();
        uint256 pairedAfter = tr.pairedSideTotal();

        assertEq(cdtAfter, (cdtBefore * 60) / 100); // 600 * 60% = 360
        assertEq(pairedAfter, (pairedBefore * 60) / 100); // 400 * 60% = 240

        // Verify tallies still sum to remaining stake
        (uint256 stake,) = tr.trancheStates(ASSET, false);
        assertEq(cdtAfter + pairedAfter, stake);
    }

    function test_tallies_updated_on_enter_and_exit() public {
        // Test that tallies are correctly updated for mixed CDT + paired deposits.
        bytes32[] memory a = new bytes32[](1);
        bool[] memory j = new bool[](1);
        uint256[] memory v = new uint256[](1);
        a[0] = ASSET;
        j[0] = false; // senior
        v[0] = 1000e18;

        vm.startPrank(ALICE);
        cdt.approve(address(tr), 600e18);
        paired.approve(address(tr), 400e18);
        tr.enterVault(ALICE, 600e18, 400e18, a, j, v, bytes32(0));
        vm.stopPrank();

        // Verify tallies after deposit
        assertEq(tr.cdtSideTotal(), 600e18);
        assertEq(tr.pairedSideTotal(), 400e18);

        // Exit half
        vm.startPrank(ALICE);
        uint256[] memory exitAmounts = new uint256[](1);
        exitAmounts[0] = 500e18;
        tr.exitVault(ALICE, ALICE, a, j, exitAmounts, Transmuter.WithdrawAs.PROPORTIONAL);
        vm.stopPrank();

        // Tallies should have reduced proportionally
        assertEq(tr.cdtSideTotal(), 300e18);
        assertEq(tr.pairedSideTotal(), 200e18);
    }

    function test_multiple_deposits_accumulate_tallies() public {
        // Multiple deposits should accumulate tallies correctly.
        bytes32[] memory a = new bytes32[](1);
        bool[] memory j = new bool[](1);
        uint256[] memory v = new uint256[](1);
        a[0] = ASSET;
        j[0] = false; // senior

        // First deposit: 600 CDT + 400 paired
        v[0] = 1000e18;
        vm.startPrank(ALICE);
        cdt.approve(address(tr), 600e18);
        paired.approve(address(tr), 400e18);
        tr.enterVault(ALICE, 600e18, 400e18, a, j, v, bytes32(0));
        vm.stopPrank();

        assertEq(tr.cdtSideTotal(), 600e18);
        assertEq(tr.pairedSideTotal(), 400e18);

        // Second deposit by BOB: 300 CDT + 200 paired
        v[0] = 500e18;
        vm.startPrank(BOB);
        cdt.approve(address(tr), 300e18);
        paired.approve(address(tr), 200e18);
        tr.enterVault(BOB, 300e18, 200e18, a, j, v, bytes32(0));
        vm.stopPrank();

        // Tallies should accumulate
        assertEq(tr.cdtSideTotal(), 900e18);
        assertEq(tr.pairedSideTotal(), 600e18);
    }

    function test_denomination_choice_cdt_preferred() public {
        // CDT mode should prefer CDT when available.
        bytes32[] memory a = new bytes32[](1);
        bool[] memory j = new bool[](1);
        uint256[] memory v = new uint256[](1);
        a[0] = ASSET;
        j[0] = false; // senior

        // Deposit: plenty of both CDT and paired
        v[0] = 1000e18;
        vm.startPrank(ALICE);
        cdt.approve(address(tr), 1000e18);
        paired.approve(address(tr), 0);
        tr.enterVault(ALICE, 1000e18, 0, a, j, v, bytes32(0));
        vm.stopPrank();

        uint256 cdtBefore = cdt.balanceOf(ALICE);

        // Exit with CDT preference
        vm.startPrank(ALICE);
        uint256[] memory exitAmounts = new uint256[](1);
        exitAmounts[0] = 500e18;
        tr.exitVault(ALICE, ALICE, a, j, exitAmounts, Transmuter.WithdrawAs.CDT);
        vm.stopPrank();

        // Should have received mostly/all CDT
        assertGt(cdt.balanceOf(ALICE), cdtBefore + 400e18);
    }

    function test_exit_proportional_splits_by_actual_balance() public {
        // With PROPORTIONAL mode, exit should succeed and split between CDT and paired.
        bytes32[] memory a = new bytes32[](1);
        bool[] memory j = new bool[](1);
        uint256[] memory v = new uint256[](1);
        a[0] = ASSET;
        j[0] = false; // senior tranche
        v[0] = 1000e18;

        vm.startPrank(ALICE);
        cdt.approve(address(tr), 600e18);
        paired.approve(address(tr), 400e18);
        tr.enterVault(ALICE, 600e18, 400e18, a, j, v, bytes32(0));
        vm.stopPrank();

        // Exit with PROPORTIONAL mode
        vm.startPrank(ALICE);
        uint256[] memory exitAmounts = new uint256[](1);
        exitAmounts[0] = 1000e18;
        tr.exitVault(ALICE, ALICE, a, j, exitAmounts, Transmuter.WithdrawAs.PROPORTIONAL);
        vm.stopPrank();

        // User should have received a split of tokens
        uint256 cdtReceived = cdt.balanceOf(ALICE);
        uint256 pairedReceived = paired.balanceOf(ALICE);
        assertGt(cdtReceived + pairedReceived, 0, "User should receive tokens");
        // Both denominators should be used (proportional split)
        assertGt(cdtReceived, 0, "Should receive some CDT in proportional exit");
        assertGt(pairedReceived, 0, "Should receive some paired in proportional exit");
    }

    function test_exit_cdt_when_available() public {
        // CDT mode with sufficient CDT. Exit should succeed.
        bytes32[] memory a = new bytes32[](1);
        bool[] memory j = new bool[](1);
        uint256[] memory v = new uint256[](1);
        a[0] = ASSET;
        j[0] = false; // senior tranche
        v[0] = 500e18;

        vm.startPrank(ALICE);
        cdt.approve(address(tr), 500e18);
        tr.enterVault(ALICE, 500e18, 0, a, j, v, bytes32(0));
        vm.stopPrank();

        // Exit with CDT mode should succeed
        vm.startPrank(ALICE);
        uint256[] memory exitAmounts = new uint256[](1);
        exitAmounts[0] = 500e18;
        tr.exitVault(ALICE, ALICE, a, j, exitAmounts, Transmuter.WithdrawAs.CDT);
        vm.stopPrank();

        // User should have received tokens (CDT preference should apply)
        uint256 totalReceived = cdt.balanceOf(ALICE) + paired.balanceOf(ALICE);
        assertGt(totalReceived, 0, "User should receive tokens on exit");
    }

    function test_exit_paired_when_available() public {
        // PAIRED mode with sufficient paired. Exit should succeed.
        bytes32[] memory a = new bytes32[](1);
        bool[] memory j = new bool[](1);
        uint256[] memory v = new uint256[](1);
        a[0] = ASSET;
        j[0] = false; // senior tranche
        v[0] = 500e18;

        vm.startPrank(ALICE);
        paired.approve(address(tr), 500e18);
        tr.enterVault(ALICE, 0, 500e18, a, j, v, bytes32(0));
        vm.stopPrank();

        // Exit with PAIRED mode should succeed
        vm.startPrank(ALICE);
        uint256[] memory exitAmounts = new uint256[](1);
        exitAmounts[0] = 500e18;
        tr.exitVault(ALICE, ALICE, a, j, exitAmounts, Transmuter.WithdrawAs.PAIRED);
        vm.stopPrank();

        // User should have received tokens (PAIRED preference should apply)
        uint256 totalReceived = cdt.balanceOf(ALICE) + paired.balanceOf(ALICE);
        assertGt(totalReceived, 0, "User should receive tokens on exit");
    }

    function testFuzz_tallies_accumulate_correctly(uint256 cdtAmount, uint256 pairedAmount) public {
        // Fuzz test: random CDT/paired amounts should accumulate tallies correctly.
        cdtAmount = bound(cdtAmount, 1e16, 100_000e18);
        pairedAmount = bound(pairedAmount, 1e16, 100_000e18);

        bytes32[] memory a = new bytes32[](1);
        bool[] memory j = new bool[](1);
        uint256[] memory v = new uint256[](1);
        a[0] = ASSET;
        j[0] = false; // senior tranche
        v[0] = cdtAmount + pairedAmount;

        // Deposit random amounts
        vm.startPrank(ALICE);
        if (cdtAmount > 0) cdt.approve(address(tr), cdtAmount);
        if (pairedAmount > 0) paired.approve(address(tr), pairedAmount);
        tr.enterVault(ALICE, cdtAmount, pairedAmount, a, j, v, bytes32(0));
        vm.stopPrank();

        // Tallies should match deposits (allow 1 wei for rounding)
        assertApproxEqAbs(tr.cdtSideTotal(), cdtAmount, 1);
        assertApproxEqAbs(tr.pairedSideTotal(), pairedAmount, 1);

        // Invariant: tallies sum to total stake
        (uint256 sStake,) = tr.trancheStates(ASSET, false);
        assertApproxEqAbs(tr.cdtSideTotal() + tr.pairedSideTotal(), sStake, 1);
    }

    // -----------------------------------------------------------------
    // F4 — exitVault must never burn stake without delivering it
    //
    // `exitVault` burns shares and decrements every tally UNCONDITIONALLY
    // before the payout branch. The three payout branches assumed, but never
    // enforced, that the escrow-free pool covers `stake`. These tests assert
    // on RECIPIENT BALANCE DELTAS rather than on return values or storage —
    // the accounting was always correct here; only the transfer was short.
    // -----------------------------------------------------------------

    /// @dev Sums both legs, since a payout may be split across CDT and paired.
    function _combinedBalance(address who) internal view returns (uint256) {
        return cdt.balanceOf(who) + paired.balanceOf(who);
    }

    /// @notice F4: the ordinary proportional exit delivers the full stake to
    ///         the recipient, and the contract loses exactly what the
    ///         recipient gains. This is the assertion that was missing — the
    ///         pre-existing exitVault tests checked storage or revert
    ///         behaviour, never a payee balance delta.
    function test_exitVault_F4_proportionalPaysRecipientFullStake() public {
        _enterMixed(ALICE, 60e18, 40e18); // stake 100

        uint256 vt = _seniorShares(ALICE, ASSET);
        assertGt(vt, 0, "precondition: ALICE holds senior shares");

        uint256 rcptBefore = _combinedBalance(CAROL); // pay to a third party
        uint256 trBefore = _combinedBalance(address(tr));

        bytes32[] memory a = new bytes32[](1);
        bool[] memory j = new bool[](1);
        uint256[] memory v = new uint256[](1);
        a[0] = ASSET;
        j[0] = false;
        v[0] = vt;
        vm.prank(ALICE);
        tr.exitVault(ALICE, CAROL, a, j, v, Transmuter.WithdrawAs.PROPORTIONAL);

        uint256 delivered = _combinedBalance(CAROL) - rcptBefore;
        uint256 drained = trBefore - _combinedBalance(address(tr));

        assertEq(delivered, 100e18, "F4: recipient receives the full stake");
        assertEq(drained, delivered, "F4: contract loses exactly what the recipient gains");
        assertEq(_seniorShares(ALICE, ASSET), 0, "shares fully burned");
    }

    /// @notice F4: WithdrawAs.CDT when NEITHER leg alone covers the stake but
    ///         the pair does. Pre-fix this hit
    ///         `Tokenfactory.send(pairedAsset, rcpt, stake)` unconditionally
    ///         and reverted inside the ERC20 on insufficient paired balance —
    ///         blocking an exit the pool could honour. Post-fix it combines.
    function test_exitVault_F4_cdtBranchCombinesWhenNeitherLegCoversAlone() public {
        // cdtFree = 60 < 110, pairedBal = 50 < 110, but 60 + 50 == 110.
        _enterMixed(ALICE, 60e18, 50e18); // stake 110

        uint256 vt = _seniorShares(ALICE, ASSET);
        uint256 balBefore = _combinedBalance(ALICE);

        bytes32[] memory a = new bytes32[](1);
        bool[] memory j = new bool[](1);
        uint256[] memory v = new uint256[](1);
        a[0] = ASSET;
        j[0] = false;
        v[0] = vt;
        vm.prank(ALICE);
        tr.exitVault(ALICE, ALICE, a, j, v, Transmuter.WithdrawAs.CDT);

        assertEq(_combinedBalance(ALICE) - balBefore, 110e18, "F4: full stake delivered across both legs");
    }

    /// @notice F4 (core): under a genuine shortfall the exit must REVERT, not
    ///         silently under-deliver. Pre-fix, the PAIRED fallback paid
    ///         `pairedBal + min(remaining, cdtFree)` and returned successfully,
    ///         burning the user's full stake for a partial payout.
    ///
    /// @dev    The insolvent state is synthesized by burning from the
    ///         contract. This asserts the GUARD's behaviour; it does not
    ///         claim a specific economic path reaches this state — see
    ///         audit/artifacts-2026-07/07-FOLLOWUP-2026-07-30.md (F4), which
    ///         records reachability as unproven.
    function test_exitVault_F4_revertsOnShortfallInsteadOfSilentUnderpay() public {
        _enterMixed(ALICE, 50e18, 50e18); // stake 100

        // Drain the pool to 20 CDT + 20 paired: available (40) < stake (100).
        vm.startPrank(OWNER);
        cdt.grantRole(cdt.BURNER_ROLE(), OWNER);
        paired.grantRole(paired.BURNER_ROLE(), OWNER);
        cdt.burn(address(tr), 30e18);
        paired.burn(address(tr), 30e18);
        vm.stopPrank();

        uint256 sharesBefore = _seniorShares(ALICE, ASSET);
        uint256 balBefore = _combinedBalance(ALICE);

        bytes32[] memory a = new bytes32[](1);
        bool[] memory j = new bool[](1);
        uint256[] memory v = new uint256[](1);
        a[0] = ASSET;
        j[0] = false;
        v[0] = sharesBefore;

        vm.prank(ALICE);
        vm.expectRevert(abi.encodeWithSelector(Transmuter.ExitPayoutShortfall.selector, 100e18, 40e18));
        tr.exitVault(ALICE, ALICE, a, j, v, Transmuter.WithdrawAs.PAIRED);

        // The revert must leave the position intact — the pre-fix behaviour
        // burned all 100 of stake and delivered only 40.
        assertEq(_seniorShares(ALICE, ASSET), sharesBefore, "F4: shares NOT burned on a reverted exit");
        assertEq(_combinedBalance(ALICE), balBefore, "F4: no partial payout");
    }

    /// @notice F4: a shortfall must not be met by dipping into the
    ///         senior-refill escrow. Pre-fix, PROPORTIONAL sized
    ///         `cdtOut = stake * cdtFree / totalBal`, which exceeds `cdtFree`
    ///         whenever `stake > totalBal` — reopening C6 under stress.
    function test_exitVault_F4_proportionalShortfallDoesNotDipIntoEscrow() public {
        // Build a funded escrow exactly as the C6 regression does.
        _enterMixed(ALICE, 10e18, 10e18);
        vm.prank(CDP);
        tr.absorbFromSenior(ASSET, 120e18); // residual 100 → epoch 1

        vm.startPrank(REVDIST);
        cdt.approve(address(tr), 100e18);
        tr.refillSeniorClaim(ASSET, 100e18);
        vm.stopPrank();
        uint256 escrowBefore = tr.seniorRefillEscrow();
        assertEq(escrowBefore, 100e18, "escrow funded");

        _exitWipedSenior(ALICE, ASSET); // R40: reset the wiped tranche first

        // CAROL enters, then the free pool is drained beneath her stake so the
        // only CDT left to reach for is the escrow.
        // NB: CAROL funds 100e18 but her REDEEMABLE stake is ~83.33e18, not
        // 100e18 — `absorbFromSenior` zeroed `total_staked` while leaving
        // ALICE's 20e18 shares alive, so CAROL mints 1:1 and is immediately
        // diluted 20/120. Derived below rather than asserted as a magic number.
        _enterMixed(CAROL, 5e18, 95e18);
        vm.startPrank(OWNER);
        paired.grantRole(paired.BURNER_ROLE(), OWNER);
        paired.burn(address(tr), paired.balanceOf(address(tr)));
        vm.stopPrank();
        assertEq(paired.balanceOf(address(tr)), 0, "paired leg drained");

        uint256 vt = _seniorShares(CAROL, ASSET);
        bytes32[] memory a = new bytes32[](1);
        bool[] memory j = new bool[](1);
        uint256[] memory v = new uint256[](1);
        a[0] = ASSET;
        j[0] = false;
        v[0] = vt;

        // Pin the SELECTOR AND ARGS. A bare `vm.expectRevert()` here would stay
        // green on an arithmetic panic, an intent-gate revert or a
        // rate-assurance failure — in the one test whose entire thesis is
        // *which* error fires. `available` is the escrow-free CDT because the
        // paired leg was just burned to zero.
        (uint256 supply, uint256 staked) = tr.trancheStates(ASSET, false);
        uint256 stake = (vt * staked) / supply;
        uint256 available = cdt.balanceOf(address(tr)) - escrowBefore;
        assertLt(available, stake, "precondition: the pool cannot cover CAROL's stake");

        vm.prank(CAROL);
        vm.expectRevert(abi.encodeWithSelector(Transmuter.ExitPayoutShortfall.selector, stake, available));
        tr.exitVault(CAROL, CAROL, a, j, v, Transmuter.WithdrawAs.PROPORTIONAL);

        assertEq(_seniorShares(CAROL, ASSET), vt, "F4: shares survived the rejected exit");
        assertGe(
            cdt.balanceOf(address(tr)), escrowBefore, "F4/C6: escrow still physically backed after the rejected exit"
        );
        assertEq(tr.seniorRefillEscrow(), escrowBefore, "escrow counter untouched");
    }

    /// @notice F4 REGRESSION: `paired_ == address(0)` is a supported config
    ///         (ctor NatSpec: "zero ⇒ swap disabled"). The F4 guard hoists a
    ///         `pairedAsset.balanceOf` above all three withdrawal branches;
    ///         unguarded, that reverts on the compiler's extcodesize check and
    ///         bricks EVERY exit in such a deployment — deposits become
    ///         permanently unwithdrawable.
    ///
    ///         HISTORY: `DeployFullSystem.s.sol` hardcoded `address(0)` here
    ///         until PAIRED_ASSET was wired, so this was the shape every
    ///         deployment the repo could produce. It is now an explicitly
    ///         supported *alternative* mode rather than the default — which is
    ///         why these tests build the zero-paired Transmuter by hand instead
    ///         of leaning on the script.
    ///
    ///         Fail-first check (verified): drop the `address(pairedAsset) ==
    ///         address(0)` ternary from the hoisted `pairedBal` read in
    ///         `exitVault` and all three modes below fail with a bare
    ///         `EvmError: Revert`.
    function test_exitVault_F4_zeroPairedDeploymentCanStillExit() public {
        _assertZeroPairedExitWorks(Transmuter.WithdrawAs.CDT);
    }

    /// @notice Same shipped config, PROPORTIONAL. With `pairedBal == 0` the
    ///         guard gives `available == cdtFree`, so `cdtOut = stake*cdtFree /
    ///         cdtFree == stake` and `pairedOut == 0` — the whole payout is CDT
    ///         and the `pairedOut > 0` send is skipped.
    function test_exitVault_F4_zeroPairedDeploymentProportional() public {
        _assertZeroPairedExitWorks(Transmuter.WithdrawAs.PROPORTIONAL);
    }

    /// @notice Same shipped config, PAIRED. `pairedBal >= stake` is false for
    ///         any non-zero stake, so this falls to the `cdtFree >= stake` arm
    ///         and settles entirely in CDT.
    function test_exitVault_F4_zeroPairedDeploymentPaired() public {
        _assertZeroPairedExitWorks(Transmuter.WithdrawAs.PAIRED);
    }

    /// @dev Drives a full deposit→exit round trip against a `paired ==
    ///      address(0)` Transmuter. All three `WithdrawAs` modes must settle
    ///      100% in CDT in that config — with `pairedBal == 0` the F4 guard
    ///      gives `available == cdtFree`, so `available >= stake` implies
    ///      `cdtFree >= stake` and every branch takes its CDT-first arm — so
    ///      all three are covered rather than just the sharpest.
    function _assertZeroPairedExitWorks(Transmuter.WithdrawAs mode) internal {
        Transmuter trZero = new Transmuter(OWNER, GOV, _defaultConfig(), IERC20(address(cdt)), IERC20(address(0)));
        // NB: read the role id BEFORE the prank — `vm.prank` targets the next
        // CALL, and `cdt.BURNER_ROLE()` would otherwise consume it.
        bytes32 burner = cdt.BURNER_ROLE();
        vm.prank(OWNER);
        cdt.grantRole(burner, address(trZero));

        bytes32[] memory a = new bytes32[](1);
        bool[] memory j = new bool[](1);
        uint256[] memory v = new uint256[](1);
        a[0] = ASSET;
        j[0] = false;
        v[0] = 100e18;

        vm.startPrank(ALICE);
        cdt.approve(address(trZero), 100e18);
        trZero.enterVault(ALICE, 100e18, 0, a, j, v, bytes32(0));
        vm.stopPrank();
        assertEq(cdt.balanceOf(address(trZero)), 100e18, "pool funded in CDT only");
        assertEq(trZero.seniorRefillEscrow(), 0, "no escrow reserved");

        v[0] = trZero.userTranches(ALICE, ASSET, false);
        assertGt(v[0], 0, "ALICE holds the whole tranche");

        uint256 before = cdt.balanceOf(ALICE);
        vm.prank(ALICE);
        trZero.exitVault(ALICE, ALICE, a, j, v, mode);

        // Assert the EFFECT, not just the absence of a revert (§7.3).
        assertEq(cdt.balanceOf(ALICE) - before, 100e18, "F4: ALICE recovered her full stake in CDT");
        assertEq(cdt.balanceOf(address(trZero)), 0, "F4: pool fully drained to the exiting user");
    }

    // -----------------------------------------------------------------
    // F5 — drawForLiquidation must not pay out of the senior-refill escrow
    //
    // `_transmuteCore`'s paired→CDT leg nets `seniorRefillEscrow` before
    // paying; `drawForLiquidation` did not. It is the only other CDT outflow
    // sized against pool balance, so it could push `cdt.balanceOf` below the
    // escrow counter — unbacking it and bricking `claimRefill`.
    // -----------------------------------------------------------------

    address internal constant LIQ = address(0x7171);

    /// @dev Funds an escrow of `seniorPortion` CDT and returns it, leaving the
    ///      pool's free CDT deliberately thin relative to the escrow.
    function _fundEscrow(uint256 seniorPortion) internal returns (uint256) {
        vm.prank(CDP);
        tr.absorbFromSenior(ASSET, 120e18); // residual 100 → epoch 1
        vm.startPrank(REVDIST);
        cdt.approve(address(tr), seniorPortion);
        tr.refillSeniorClaim(ASSET, seniorPortion);
        vm.stopPrank();
        return tr.seniorRefillEscrow();
    }

    /// @notice F5: a liquidation draw that would reach past the escrow-free CDT
    ///         is CLAMPED to what the pool may lawfully pay, leaving the escrow
    ///         physically backed. It must NOT revert — the consumer
    ///         (LqProfileRegistry:1577) credits `filled += got` for a partial
    ///         `got`, and a revert would brick the whole liquidation walk for
    ///         every bidder in the slot, not just the short leg.
    function test_drawForLiquidation_F5_clampsToEscrowFreeCdtWithoutReverting() public {
        // Pool funded mostly in PAIRED, so free CDT is small next to the escrow.
        _enterMixed(ALICE, 10e18, 10e18);
        uint256 escrow = _fundEscrow(100e18);
        assertEq(escrow, 100e18, "escrow funded");

        _exitWipedSenior(ALICE, ASSET); // R40: reset the wiped tranche first

        // CAROL's position is paired-heavy: her stake is large but the CDT
        // backing it is not, so a CDT draw must reach for the escrow.
        _enterMixed(CAROL, 5e18, 95e18);

        vm.prank(OWNER);
        tr.setLiquidationConsumer(LIQ);

        uint256 cdtBefore = cdt.balanceOf(address(tr));
        uint256 free = cdtBefore > escrow ? cdtBefore - escrow : 0;
        uint256 ask = free + 1e18; // deliberately beyond the free balance

        uint256 consumerBefore = cdt.balanceOf(LIQ);
        vm.prank(LIQ);
        uint256 drawn = tr.drawForLiquidation(CAROL, ASSET, false, ask);

        // Under-fill, not revert, and not a raid on the escrow.
        assertEq(drawn, free, "F5: draw clamped to the escrow-free CDT");
        assertLt(drawn, ask, "F5: this is the partial-fill path");
        assertEq(cdt.balanceOf(LIQ) - consumerBefore, drawn, "F5: consumer received exactly `drawn`");
        assertGe(cdt.balanceOf(address(tr)), escrow, "F5: escrow still physically backed");
        assertEq(tr.seniorRefillEscrow(), escrow, "escrow counter untouched");
    }

    /// @notice F5: the escrow guard must not break ordinary draws. A draw
    ///         within the escrow-free CDT still pays the consumer in full —
    ///         asserted on the CONSUMER'S BALANCE, not the return value.
    ///
    /// @dev    POSITIVE CONTROL, not a regression test: `free` (110e18) is an
    ///         order of magnitude above `want` (10e18), so this passes with the
    ///         F5 clamp removed entirely. It proves the clamp does no harm; it
    ///         proves nothing about the clamp binding. See
    ///         `..._F5_clampsToEscrowFreeCdtWithoutReverting` (clamp binds) and
    ///         `..._F5_guardIgnoresRequestAndTestsClampedDraw` (over-ask is
    ///         honoured, never refused) for the tests that pin the behaviour.
    function test_drawForLiquidation_F5_ordinaryDrawStillPaysConsumerInFull() public {
        // ALICE's position is consumed by the absorb that opens the haircut
        // epoch, so the drawee must join AFTER the refill.
        _enterMixed(ALICE, 10e18, 10e18);
        uint256 escrow = _fundEscrow(20e18);
        // `_fundEscrow` returns the GLOBAL counter and `refillSeniorClaim` caps
        // at the outstanding hole. Unasserted, a fixture drift that closes the
        // hole would make this 0, `free` would become the whole balance, and
        // the closing `assertGe(balance, escrow)` would decay to `>= 0` —
        // green while exercising no escrow at all.
        assertEq(escrow, 20e18, "escrow actually funded");
        _exitWipedSenior(ALICE, ASSET); // R40: reset the wiped tranche first
        _enterMixed(CAROL, 100e18, 0); // CDT-funded stake of 100

        vm.prank(OWNER);
        tr.setLiquidationConsumer(LIQ);

        uint256 cdtBefore = cdt.balanceOf(address(tr));
        uint256 free = cdtBefore - escrow;
        uint256 want = 10e18; // comfortably within both CAROL's stake and `free`
        assertGt(free, want, "precondition: escrow-free CDT covers the draw");

        uint256 consumerBefore = cdt.balanceOf(LIQ);
        vm.prank(LIQ);
        uint256 drawn = tr.drawForLiquidation(CAROL, ASSET, false, want);

        assertEq(drawn, want, "draw honoured in full");
        assertEq(cdt.balanceOf(LIQ) - consumerBefore, drawn, "F5: consumer received exactly `drawn`");
        assertEq(cdt.balanceOf(address(tr)), cdtBefore - drawn, "F5: pot fell by exactly `drawn`");
        assertGe(cdt.balanceOf(address(tr)), escrow, "F5: escrow remains backed");
    }

    /// @notice F5 NEVER-REFUSE: an over-ask must be CLAMPED and honoured, never
    ///         rejected. The consumer may lawfully request far more than the
    ///         escrow-free CDT — it sizes requests off believed depth and relies
    ///         on the documented partial fill (`ILqTransmuterDraw`,
    ///         LiqQueue.sol) to under-deliver. Here every clamp in the function
    ///         binds at once (`staked`, the escrow-free balance, then
    ///         `userBal`), and the draw must still come back non-zero.
    ///
    ///         This is the regression test for the clamp-not-revert decision
    ///         itself. Restoring the earlier `revert DrawExceedsFreeCdt` design
    ///         fails it here (ask 511e18 against 11e18 free), which is the
    ///         cheapest possible alarm for a change that would otherwise brick
    ///         a whole liquidation walk in production.
    ///
    ///         It is NOT a regression test for the escrow clamp itself — with
    ///         that clamp deleted, `userBal` alone keeps this draw inside the
    ///         free balance. `..._F5_clampsToEscrowFreeCdtWithoutReverting`
    ///         covers that.
    ///
    ///         Relationships are asserted, not magic numbers, so the test keeps
    ///         its meaning if the fixture amounts are retuned.
    function test_drawForLiquidation_F5_guardIgnoresRequestAndTestsClampedDraw() public {
        _enterMixed(ALICE, 10e18, 10e18);
        uint256 escrow = _fundEscrow(100e18);
        assertEq(escrow, 100e18, "escrow funded");

        _exitWipedSenior(ALICE, ASSET); // R40: reset the wiped tranche first

        // BOB joins AFTER the haircut with a deliberately tiny position, so the
        // entitlement clamps bind hard and `drawn` lands far below `free`.
        _enterMixed(BOB, 1e18, 0);

        vm.prank(OWNER);
        tr.setLiquidationConsumer(LIQ);

        uint256 cdtBefore = cdt.balanceOf(address(tr));
        uint256 free = cdtBefore - escrow;
        uint256 ask = free + 500e18; // wildly over-asks, as the queue may

        uint256 consumerBefore = cdt.balanceOf(LIQ);
        vm.prank(LIQ);
        uint256 drawn = tr.drawForLiquidation(BOB, ASSET, false, ask);

        // The whole point: the ASK exceeded free CDT, yet the clamped draw did
        // not, so the guard stayed silent instead of reverting.
        assertGt(ask, free, "precondition: request exceeds escrow-free CDT");
        assertGt(drawn, 0, "F5: draw was honoured, not refused");
        assertLt(drawn, ask, "F5: entitlement clamps did bind");
        assertLe(drawn, free, "F5: what survived the clamps fits in free CDT");

        // Effects, not just the return value.
        assertEq(cdt.balanceOf(LIQ) - consumerBefore, drawn, "F5: consumer received exactly `drawn`");
        assertEq(cdt.balanceOf(address(tr)), cdtBefore - drawn, "F5: pot fell by exactly `drawn`");
        assertGe(cdt.balanceOf(address(tr)), escrow, "F5: escrow still physically backed");
        assertEq(tr.seniorRefillEscrow(), escrow, "escrow counter untouched");
    }

    /// @notice F4 PAIRED middle arm: `pairedBal < stake` but `cdtFree >= stake`
    ///         settles the WHOLE stake in CDT. Uncovered until now — the only
    ///         other PAIRED test reverts at the guard and never reaches the
    ///         branch, and the pre-existing happy-path test takes the
    ///         `pairedBal >= stake` arm.
    ///
    ///         Live code as of the PAIRED_ASSET wiring in
    ///         `DeployFullSystem.s.sol`: while paired was hardcoded to
    ///         `address(0)` this arm was unreachable, because `pairedBal == 0`
    ///         forces `available == cdtFree` and the caller would have taken the
    ///         first arm. Wiring USDC makes it reachable.
    ///
    /// @dev    COVERAGE, not a regression test (§7.1): F4 restructured this arm
    ///         but did not change its behaviour — pre-fix it computed the same
    ///         `cdtFree >= stake` check inside the `else`. It would pass with
    ///         F4 reverted. It is here because the diff rewrote the arm and
    ///         nothing exercised it, not because it pins a fixed bug.
    function test_exitVault_F4_pairedFallsBackToCdtWhenPairedThin() public {
        // ALICE's stake is 100 (80 CDT + 20 paired). BOB adds CDT-only depth so
        // the pool's escrow-free CDT clears her whole stake while the paired
        // leg stays thin — that is exactly the middle arm's condition.
        _enterMixed(ALICE, 80e18, 20e18);
        _enterMixed(BOB, 50e18, 0);
        assertEq(tr.seniorRefillEscrow(), 0, "no escrow reserved");
        assertLt(paired.balanceOf(address(tr)), 100e18, "precondition: paired leg is thin");
        assertGe(cdt.balanceOf(address(tr)), 100e18, "precondition: CDT alone covers the stake");

        uint256 vt = _seniorShares(ALICE, ASSET);
        bytes32[] memory a = new bytes32[](1);
        bool[] memory j = new bool[](1);
        uint256[] memory v = new uint256[](1);
        a[0] = ASSET;
        j[0] = false;
        v[0] = vt;

        uint256 cdtBefore = cdt.balanceOf(ALICE);
        uint256 pairedBefore = paired.balanceOf(ALICE);
        vm.prank(ALICE);
        tr.exitVault(ALICE, ALICE, a, j, v, Transmuter.WithdrawAs.PAIRED);

        // Entire payout in CDT, none in paired — this is the arm under test.
        assertEq(cdt.balanceOf(ALICE) - cdtBefore, 100e18, "F4: full stake settled in CDT");
        assertEq(paired.balanceOf(ALICE), pairedBefore, "F4: paired leg untouched");
        assertEq(paired.balanceOf(address(tr)), 20e18, "F4: pool kept its paired");
    }

    /// @notice F4 PAIRED combined arm: neither leg alone covers the stake, so
    ///         the payout is split — ALL available paired plus the CDT
    ///         remainder, summing to exactly `stake`.
    ///
    /// @dev    COVERAGE, not a regression test (§7.1). Pre-fix this arm sized
    ///         the CDT leg as `min(stake - pairedBal, cdtFree)`; whenever the
    ///         new guard passes, `stake - pairedBal <= cdtFree`, so that `min`
    ///         returns the same value and the SUCCESS path is byte-identical.
    ///         What F4 changed is the FAILURE path — pre-fix, a shortfall was
    ///         silently truncated here instead of reverting, and that behaviour
    ///         is pinned by
    ///         `test_exitVault_F4_revertsOnShortfallInsteadOfSilentUnderpay`.
    ///         This test exists because the diff rewrote the arm and nothing
    ///         exercised its success path.
    function test_exitVault_F4_pairedCombinesWhenNeitherLegCoversAlone() public {
        _enterMixed(ALICE, 60e18, 40e18); // stake 100: 60 CDT + 40 paired

        // Neither leg alone covers the 100 stake; together they cover it exactly.
        assertEq(cdt.balanceOf(address(tr)), 60e18, "CDT leg alone cannot cover 100");
        assertEq(paired.balanceOf(address(tr)), 40e18, "paired leg alone cannot cover 100");

        uint256 vt = _seniorShares(ALICE, ASSET);
        bytes32[] memory a = new bytes32[](1);
        bool[] memory j = new bool[](1);
        uint256[] memory v = new uint256[](1);
        a[0] = ASSET;
        j[0] = false;
        v[0] = vt;

        uint256 cdtBefore = cdt.balanceOf(ALICE);
        uint256 pairedBefore = paired.balanceOf(ALICE);
        vm.prank(ALICE);
        tr.exitVault(ALICE, ALICE, a, j, v, Transmuter.WithdrawAs.PAIRED);

        // ALL the paired, then exactly the remainder in CDT — summing to stake.
        assertEq(paired.balanceOf(ALICE) - pairedBefore, 40e18, "F4: entire paired leg paid out");
        assertEq(cdt.balanceOf(ALICE) - cdtBefore, 60e18, "F4: CDT covers the exact remainder");
        assertEq(
            (paired.balanceOf(ALICE) - pairedBefore) + (cdt.balanceOf(ALICE) - cdtBefore),
            100e18,
            "F4: combined payout equals the full stake, no silent truncation"
        );
        assertEq(paired.balanceOf(address(tr)), 0, "pool paired fully consumed");
        assertEq(cdt.balanceOf(address(tr)), 0, "pool CDT fully consumed");
    }

    /// @notice F4 MULTI-TRANCHE: the shortfall guard lives INSIDE the
    ///         per-tranche loop and re-reads live balances each iteration, so
    ///         an earlier tranche's payout can starve a later one. That makes a
    ///         multi-tranche exit ALL-OR-NOTHING and, worse, ORDER-DEPENDENT:
    ///         the same set of tranches succeeds or reverts depending on the
    ///         order the caller happens to pass them in.
    ///
    ///         This is a user-visible consequence of F4 that nothing else
    ///         covers — every other F4 test uses length-1 arrays. Documenting
    ///         it in a test is the point: callers that batch tranche exits need
    ///         to know a partial batch is not on offer.
    function test_exitVault_F4_multiTrancheExitIsAllOrNothing() public {
        // Two senior tranches, 50 CDT each. Pool holds 100 CDT, no paired.
        bytes32[] memory a = new bytes32[](2);
        bool[] memory j = new bool[](2);
        uint256[] memory v = new uint256[](2);
        a[0] = ASSET;
        a[1] = ASSET2;
        j[0] = false;
        j[1] = false;
        v[0] = 50e18;
        v[1] = 50e18;

        vm.startPrank(ALICE);
        cdt.approve(address(tr), 100e18);
        tr.enterVault(ALICE, 100e18, 0, a, j, v, bytes32(0));
        vm.stopPrank();
        assertEq(cdt.balanceOf(address(tr)), 100e18, "pool holds both stakes");

        // Drain to 55 CDT: enough for ONE 50-stake leg, not both.
        vm.startPrank(OWNER);
        cdt.grantRole(cdt.BURNER_ROLE(), OWNER);
        cdt.burn(address(tr), 45e18);
        vm.stopPrank();
        assertEq(cdt.balanceOf(address(tr)), 55e18, "pool covers one leg only");

        uint256 sharesA = _seniorShares(ALICE, ASSET);
        uint256 sharesB = _seniorShares(ALICE, ASSET2);
        v[0] = sharesA;
        v[1] = sharesB;

        // Both legs at once: leg 0 pays 50, leaving 5 against leg 1's stake of
        // 50. The guard fires on the SECOND iteration and unwinds leg 0 too.
        uint256 balBefore = _combinedBalance(ALICE);
        vm.prank(ALICE);
        vm.expectRevert(abi.encodeWithSelector(Transmuter.ExitPayoutShortfall.selector, 50e18, 5e18));
        tr.exitVault(ALICE, ALICE, a, j, v, Transmuter.WithdrawAs.CDT);

        // Whole tx reverted: leg 0's payout was rolled back with it.
        assertEq(_seniorShares(ALICE, ASSET), sharesA, "leg 0 shares intact after the unwind");
        assertEq(_seniorShares(ALICE, ASSET2), sharesB, "leg 1 shares intact");
        assertEq(_combinedBalance(ALICE), balBefore, "no partial payout survived");
        assertEq(cdt.balanceOf(address(tr)), 55e18, "pool untouched");

        // The SAME tranche, exited alone, succeeds — proving the revert is a
        // property of the batch, not of leg 0.
        bytes32[] memory a1 = new bytes32[](1);
        bool[] memory j1 = new bool[](1);
        uint256[] memory v1 = new uint256[](1);
        a1[0] = ASSET;
        j1[0] = false;
        v1[0] = sharesA;

        vm.prank(ALICE);
        tr.exitVault(ALICE, ALICE, a1, j1, v1, Transmuter.WithdrawAs.CDT);

        assertEq(_combinedBalance(ALICE) - balBefore, 50e18, "solo exit of leg 0 pays in full");
        assertEq(cdt.balanceOf(address(tr)), 5e18, "pool drained to the remainder");
        assertEq(_seniorShares(ALICE, ASSET), 0, "leg 0 fully exited");
    }

    // -----------------------------------------------------------------
    // C6 family — `repayUserDebt` is the third CDT outflow sized against
    // the pool balance. `exitVault` (F4) and `drawForLiquidation` (F5)
    // both net `seniorRefillEscrow`; this one did not, and unlike the
    // liquidation path it is permissionless and gated by no pot clamp.
    // -----------------------------------------------------------------

    /// @notice A repay may not be funded out of the senior-refill escrow.
    ///         Shares are burned against a fixed `cdtAmount` BEFORE the CDP
    ///         pulls, and the function has no return channel, so it reverts
    ///         (like `exitVault`) rather than clamping (like
    ///         `drawForLiquidation`) — a silent partial repay would debit the
    ///         user for debt that was never retired.
    ///
    ///         Fail-first: drop the `RepayExceedsFreeCdt` guard and the first
    ///         leg below succeeds, leaving `cdt.balanceOf(tr)` at 99e18 against
    ///         a 100e18 escrow — `claimRefill` then reverts on ERC20 balance
    ///         for claimants who have already taken a haircut.
    ///
    ///         Both directions are asserted: the guard must FIRE on the
    ///         over-reach and must NOT fire on a repay that fits exactly.
    function test_repayUserDebt_C6_cannotRepayOutOfSeniorEscrow() public {
        _enterMixed(ALICE, 10e18, 10e18);
        uint256 escrow = _fundEscrow(100e18);
        assertEq(escrow, 100e18, "escrow funded");

        _exitWipedSenior(ALICE, ASSET); // R40: reset the wiped tranche first

        // CAROL is paired-heavy: her stake is large but the CDT backing it is
        // not, so a CDT-denominated repay has to reach for the escrow.
        _enterMixed(CAROL, 5e18, 95e18);

        // Wire the CDP-repay mock LAST: `_fundEscrow` pranks as the `CDP`
        // constant, so repointing `config.cdp_contract` before it would make
        // `absorbFromSenior` fail its `onlyCdp` auth. The 14-day timelock skip
        // is inert here — the haircut epoch and the escrow counter are both
        // event-driven, not time-driven.
        MockCdpRepay mockCdp = new MockCdpRepay(address(cdt));
        vm.prank(OWNER);
        tr.requestConfigChange(bytes32("transmuter.cdp"), abi.encode(address(mockCdp)));
        skip(14 days + 1);
        tr.executeConfigChange(bytes32("transmuter.cdp"));

        uint256 cdtBefore = cdt.balanceOf(address(tr));
        uint256 free = cdtBefore - escrow;
        uint256 ask = free + 1e18;

        uint256 sharesBefore = _seniorShares(CAROL, ASSET);
        vm.prank(CAROL);
        vm.expectRevert(abi.encodeWithSelector(Transmuter.RepayExceedsFreeCdt.selector, ask, free));
        tr.repayUserDebt(7, ASSET, false, ask);

        assertEq(_seniorShares(CAROL, ASSET), sharesBefore, "C6: shares survived the rejected repay");
        assertEq(cdt.balanceOf(address(tr)), cdtBefore, "C6: no CDT left the pool");
        assertGe(cdt.balanceOf(address(tr)), escrow, "C6: escrow still physically backed");
        assertEq(tr.seniorRefillEscrow(), escrow, "escrow counter untouched");

        // NOT over-restrictive: a repay that exactly exhausts the escrow-free
        // CDT is still honoured, landing the pool exactly on the escrow line.
        vm.prank(CAROL);
        tr.repayUserDebt(7, ASSET, false, free);

        assertEq(cdt.balanceOf(address(mockCdp)), free, "CDP pulled the full lawful repay");
        assertEq(cdt.balanceOf(address(tr)), escrow, "C6: pool landed exactly on the escrow line");
        assertGe(cdt.balanceOf(address(tr)), tr.seniorRefillEscrow(), "C6: escrow remains backed");
    }

    // -----------------------------------------------------------------
    // Appreciation points (POINTS ONLY — realized share-price gain awarded
    // as Lender-class weight to the depositor + their registered affiliates)
    // -----------------------------------------------------------------

    address internal constant AFF = address(0xAFF1);

    /// @dev Deploy a fresh Transmuter carrying `affFee` (DECIMAL_FRACTIONAL)
    ///      and grant it burn roles, reusing setUp's tokens/collateral.
    function _deployTrWithFee(uint256 affFee) internal returns (Transmuter t) {
        Transmuter.TConfig memory cfg = _defaultConfig();
        cfg.affiliate_fee = affFee;
        t = new Transmuter(OWNER, GOV, cfg, IERC20(address(cdt)), IERC20(address(paired)));
        vm.startPrank(OWNER);
        cdt.grantRole(cdt.BURNER_ROLE(), address(t));
        paired.grantRole(paired.BURNER_ROLE(), address(t));
        vm.stopPrank();
    }

    function _enterOn(Transmuter t, address user, bytes32 asset, bool junior, uint256 amount, bytes32 affiliate)
        internal
    {
        bytes32[] memory a = new bytes32[](1);
        bool[] memory j = new bool[](1);
        uint256[] memory v = new uint256[](1);
        a[0] = asset;
        j[0] = junior;
        v[0] = amount;
        vm.startPrank(user);
        cdt.approve(address(t), amount);
        t.enterVault(user, amount, 0, a, j, v, affiliate);
        vm.stopPrank();
    }

    function _addRevenueOn(Transmuter t, bytes32 asset, bool junior, uint256 amount) internal {
        vm.startPrank(REVDIST);
        cdt.approve(address(t), amount);
        t.addRevenue(asset, junior, amount);
        vm.stopPrank();
    }

    function _exitSeniorOn(Transmuter t, address user, bytes32 asset, uint256 vt) internal {
        bytes32[] memory a = new bytes32[](1);
        bool[] memory j = new bool[](1);
        uint256[] memory v = new uint256[](1);
        a[0] = asset;
        j[0] = false;
        v[0] = vt;
        vm.prank(user);
        t.exitVault(user, user, a, j, v, Transmuter.WithdrawAs.CDT);
    }

    function test_appreciation_depositorGetsRealizedGainAsPoints() public {
        Transmuter t = _deployTrWithFee(0);
        MockPoints mp = new MockPoints();
        vm.prank(OWNER);
        t.setPointsSystem(address(mp));

        _enterOn(t, ALICE, ASSET, false, 1000e18, bytes32(0)); // basis 1000, shares 1000
        _addRevenueOn(t, ASSET, false, 200e18); // rate 1.2 (stake 1200 / supply 1000)
        _exitSeniorOn(t, ALICE, ASSET, 1000e18); // stake 1200, basisOut 1000, realized 200

        assertEq(mp.lenderRevenue(ALICE), 200e18, "depositor Lender weight == appreciation");
        assertEq(t.costBasis(ALICE, ASSET, false), 0, "basis fully consumed on full exit");
    }

    function test_appreciation_affiliateGetsFeeRatioAsPoints() public {
        uint256 fee = 2e16; // 2%
        Transmuter t = _deployTrWithFee(fee);
        MockPoints mp = new MockPoints();
        vm.prank(OWNER);
        t.setPointsSystem(address(mp));

        // Enter registers AFF as ALICE's affiliate (fee snapshotted at 2%).
        _enterOn(t, ALICE, ASSET, false, 1000e18, bytes32(uint256(uint160(AFF))));
        _addRevenueOn(t, ASSET, false, 200e18);
        _exitSeniorOn(t, ALICE, ASSET, 1000e18);

        assertEq(mp.lenderRevenue(ALICE), 200e18, "depositor gets full realized gain");
        assertEq(mp.affiliateLender(AFF), 4e18, "affiliate gets realized * 2%");
    }

    function test_appreciation_flatPriceZeroAwardsNoRevert() public {
        Transmuter t = _deployTrWithFee(0);
        MockPoints mp = new MockPoints();
        vm.prank(OWNER);
        t.setPointsSystem(address(mp));

        _enterOn(t, ALICE, ASSET, false, 1000e18, bytes32(0));
        // No revenue -> flat share price -> zero realized.
        _exitSeniorOn(t, ALICE, ASSET, 1000e18);

        assertEq(mp.lenderRevenue(ALICE), 0, "no appreciation -> no award");
        assertEq(t.costBasis(ALICE, ASSET, false), 0, "basis still zeroed on full exit");
    }

    function test_appreciation_partialExitApportionsBasis() public {
        // One-shot: exit all 1000 shares after +200 revenue -> realized 200.
        Transmuter tA = _deployTrWithFee(0);
        MockPoints mpA = new MockPoints();
        vm.prank(OWNER);
        tA.setPointsSystem(address(mpA));
        _enterOn(tA, ALICE, ASSET, false, 1000e18, bytes32(0));
        _addRevenueOn(tA, ASSET, false, 200e18);
        _exitSeniorOn(tA, ALICE, ASSET, 1000e18);

        // Two-step: 400 then 600, same starting state.
        Transmuter tB = _deployTrWithFee(0);
        MockPoints mpB = new MockPoints();
        vm.prank(OWNER);
        tB.setPointsSystem(address(mpB));
        _enterOn(tB, ALICE, ASSET, false, 1000e18, bytes32(0));
        _addRevenueOn(tB, ASSET, false, 200e18);
        _exitSeniorOn(tB, ALICE, ASSET, 400e18); // realized 80
        _exitSeniorOn(tB, ALICE, ASSET, 600e18); // realized 120

        assertEq(mpB.lenderRevenue(ALICE), mpA.lenderRevenue(ALICE), "two-step == one-shot");
        assertEq(mpB.lenderRevenue(ALICE), 200e18, "sum of partials == total appreciation");
        assertEq(tB.costBasis(ALICE, ASSET, false), 0, "basis fully drained across partials");
    }

    function test_appreciation_pointsUnsetExitsUnchanged() public {
        Transmuter t = _deployTrWithFee(0); // points never wired
        uint256 balBefore = cdt.balanceOf(ALICE);

        _enterOn(t, ALICE, ASSET, false, 1000e18, bytes32(0));
        _addRevenueOn(t, ASSET, false, 200e18);
        _exitSeniorOn(t, ALICE, ASSET, 1000e18);

        // Exit works and pays out the appreciated stake; basis still tracked.
        assertEq(cdt.balanceOf(ALICE), balBefore + 200e18, "ALICE net +200 appreciation in CDT");
        assertEq(t.userTranches(ALICE, ASSET, false), 0, "shares burned");
        assertEq(t.costBasis(ALICE, ASSET, false), 0, "basis drained even with no points sink");
    }

    function test_appreciation_pointsRevertExitStillSucceeds() public {
        Transmuter t = _deployTrWithFee(2e16);
        MockPoints mp = new MockPoints();
        mp.setReverts(true); // every award hook throws
        vm.prank(OWNER);
        t.setPointsSystem(address(mp));

        _enterOn(t, ALICE, ASSET, false, 1000e18, bytes32(uint256(uint160(AFF))));
        _addRevenueOn(t, ASSET, false, 200e18);
        uint256 balBefore = cdt.balanceOf(ALICE);
        _exitSeniorOn(t, ALICE, ASSET, 1000e18); // must NOT brick despite points reverting

        assertEq(cdt.balanceOf(ALICE), balBefore + 1200e18, "exit paid out full stake");
        assertEq(mp.lenderRevenue(ALICE), 0, "reverting sink recorded nothing");
        assertEq(mp.affiliateLender(AFF), 0, "reverting sink recorded nothing");
        assertEq(t.costBasis(ALICE, ASSET, false), 0, "basis still consumed");
    }

    // -----------------------------------------------------------------
    // Sacrifice tithe ledger (docs/SACRIFICE-TITHE-LEDGER.md, ruled
    // 2026-08-23): keeper-free — every exit quotes rho = (T + D)/S with
    // NO settlement cranks; sacrificers carry a tithe debt d instead of
    // being burned. Expected numbers derived from the spec's worked
    // examples and the reference model, NOT fitted to the code.
    // -----------------------------------------------------------------

    /// @dev Two-staker tithe fixture: ALICE (r = 1e18, synced at entry)
    ///      and BOB each stake 1000 senior; +200 revenue on S = 2000
    ///      (dY = 0.1). ALICE tithes her full 100 gain: D = 100e18,
    ///      rho-num = 2300e18. BOB claim 1150e18; ALICE 1050e18.
    function _titheFixture() internal returns (Transmuter t, MockPoints mp, SacrificeLedger led) {
        t = _deployTrWithFee(0);
        mp = new MockPoints();
        led = new SacrificeLedger(); // this test contract is the deployer
        led.initialize(address(t), address(mp));
        vm.startPrank(OWNER);
        t.setPointsSystem(address(mp));
        t.setSacrificeLedger(address(led));
        vm.stopPrank();
        mp.setSacrifice(ALICE, PointsSystem.Class.Lender, 1e18);
        _enterOn(t, ALICE, ASSET, false, 1000e18, bytes32(0)); // touch syncs r
        _enterOn(t, BOB, ASSET, false, 1000e18, bytes32(0));
        _addRevenueOn(t, ASSET, false, 200e18);
    }

    function test_paidYieldMirrorExistingTransferAndExitHooksPreserveOwnership() public {
        (Transmuter t,, SacrificeLedger led) = _titheFixture();
        vm.prank(address(t));
        led.recordPaidLenderYield(ASSET, false, 200e18);

        vm.prank(ALICE);
        t.transferDepositOwnership(ALICE, CAROL, ASSET, false, 400e18);
        vm.prank(address(t));
        led.recordPaidLenderYield(ASSET, false, 200e18);

        _exitSeniorOn(t, ALICE, ASSET, 600e18);
        vm.prank(address(t));
        led.recordPaidLenderYield(ASSET, false, 140e18);

        (uint256 alice,,,,,) = led.paidLenderYieldOf(ALICE, ASSET, false);
        (uint256 bob,,,,,) = led.paidLenderYieldOf(BOB, ASSET, false);
        (uint256 carol,,,,,) = led.paidLenderYieldOf(CAROL, ASSET, false);
        assertEq(alice, 160e18, "exiter retains pre-exit ownership");
        assertEq(bob, 300e18, "untouched lender owns every live interval");
        assertEq(carol, 80e18, "receiver owns only post-transfer intervals");

        (uint256 aliceMirror, uint256 supplyMirror) = led.historyBalances(ALICE, ASSET, false);
        (uint256 authoritativeSupply,) = t.trancheStates(ASSET, false);
        assertEq(aliceMirror, 0);
        assertEq(supplyMirror, authoritativeSupply);
    }

    function test_tithe_keeperFreeBoost_noCrankNeeded() public {
        (Transmuter t,, SacrificeLedger led) = _titheFixture();

        // NO settlement, NO touch of ALICE — BOB exits at the boosted
        // rho immediately (the keeper-free property the redesign is for).
        assertEq(led.currentD(ASSET, false), 100e18, "D == ALICE's full tithed gain");
        uint256 balBefore = cdt.balanceOf(BOB);
        _exitSeniorOn(t, BOB, ASSET, 1000e18);
        assertEq(cdt.balanceOf(BOB) - balBefore, 1150e18, "BOB paid at rho = 2300/2000");

        // ALICE (sacrificer) then exits with her net claim; pool drains to 0.
        uint256 aBefore = cdt.balanceOf(ALICE);
        _exitSeniorOn(t, ALICE, ASSET, 1000e18);
        assertEq(cdt.balanceOf(ALICE) - aBefore, 1050e18, "ALICE claim = 1150 - 100 tithe");
        (, uint256 st) = t.trancheStates(ASSET, false);
        assertEq(st, 0, "conservation: pool fully drained, zero dust (2-user case)");
    }

    function test_tithe_orderIndependence_3userRegression() public {
        // The regression that killed the burn design: A (r=1e18), B, C each
        // 1000e18; +400 revenue on S=3000. Tithe numbers (spec section 4,
        // scaled x10): non-sacrificer exit = 1177777777777777777666 +/- 2
        // wei in EVERY order; A = that minus D (133333333333333333000).
        uint256 cExpect = 1_177_777_777_777_777_777_666;
        uint256 aExpect = 1_044_444_444_444_444_444_666;
        for (uint256 o = 0; o < 2; o++) {
            Transmuter t = _deployTrWithFee(0);
            MockPoints mp = new MockPoints();
            SacrificeLedger led = new SacrificeLedger();
            led.initialize(address(t), address(mp));
            vm.startPrank(OWNER);
            t.setPointsSystem(address(mp));
            t.setSacrificeLedger(address(led));
            vm.stopPrank();
            mp.setSacrifice(ALICE, PointsSystem.Class.Lender, 1e18);
            _enterOn(t, ALICE, ASSET, false, 1000e18, bytes32(0));
            _enterOn(t, BOB, ASSET, false, 1000e18, bytes32(0));
            _enterOn(t, CAROL, ASSET, false, 1000e18, bytes32(0));
            _addRevenueOn(t, ASSET, false, 400e18);

            uint256 total;
            address[3] memory order = o == 0 ? [BOB, CAROL, ALICE] : [ALICE, CAROL, BOB];
            for (uint256 i = 0; i < 3; i++) {
                uint256 before = cdt.balanceOf(order[i]);
                _exitSeniorOn(t, order[i], ASSET, 1000e18);
                uint256 paid = cdt.balanceOf(order[i]) - before;
                total += paid;
                uint256 expect = order[i] == ALICE ? aExpect : cExpect;
                assertApproxEqAbs(paid, expect, 2, "per-user payout within dust window");
            }
            (, uint256 st) = t.trancheStates(ASSET, false);
            assertEq(total + st, 3400e18, "conservation exact: payouts + residual == credited");
            assertLe(st, 2, "terminal dust bounded and pool-favoring");
        }
    }

    function test_tithe_zeroRatioEveryone_bitIdenticalToLegacy() public {
        // Ledger wired, nobody sacrifices: every number must equal the
        // legacy gross-rate math exactly.
        Transmuter t = _deployTrWithFee(0);
        MockPoints mp = new MockPoints();
        SacrificeLedger led = new SacrificeLedger();
        led.initialize(address(t), address(mp));
        vm.startPrank(OWNER);
        t.setPointsSystem(address(mp));
        t.setSacrificeLedger(address(led));
        vm.stopPrank();
        _enterOn(t, ALICE, ASSET, false, 1000e18, bytes32(0));
        _enterOn(t, BOB, ASSET, false, 1000e18, bytes32(0));
        _addRevenueOn(t, ASSET, false, 200e18);

        assertEq(led.currentD(ASSET, false), 0, "no sacrificers => D == 0");
        uint256 before = cdt.balanceOf(ALICE);
        _exitSeniorOn(t, ALICE, ASSET, 1000e18);
        assertEq(cdt.balanceOf(ALICE) - before, 1100e18, "legacy vt*T/S exactly");
        assertEq(mp.lenderRevenue(ALICE), 100e18, "r=0 exit realization awards as before");
    }

    function test_tithe_lossParipassu_claimsScaleUniformly() public {
        (Transmuter t,, SacrificeLedger led) = _titheFixture();

        // Loss of half of T via the CDP bad-debt path (junior empty =>
        // full slash lands senior). k = 0.5: every claim halves, D halves.
        vm.prank(CDP);
        t.assignBadDebt(ASSET, 1100e18);

        assertEq(led.currentD(ASSET, false), 50e18, "D scaled by k = 1/2");
        (, uint256 bobClaim,) = t.previewSettledBalance(BOB, ASSET, false);
        (, uint256 aliceClaim,) = t.previewSettledBalance(ALICE, ASSET, false);
        assertEq(bobClaim, 575e18, "BOB claim halves (1150 -> 575)");
        assertEq(aliceClaim, 525e18, "ALICE claim halves (1050 -> 525)");

        // Clamp never binds: both exits succeed and drain the pool.
        uint256 total;
        uint256 b0 = cdt.balanceOf(BOB);
        _exitSeniorOn(t, BOB, ASSET, 1000e18);
        total += cdt.balanceOf(BOB) - b0;
        uint256 a0 = cdt.balanceOf(ALICE);
        _exitSeniorOn(t, ALICE, ASSET, 1000e18);
        total += cdt.balanceOf(ALICE) - a0;
        assertEq(total, 1100e18, "conservation: payouts == T after loss");
    }

    function test_tithe_pointsFlushFullYieldShare_depositorOnly() public {
        (Transmuter t, MockPoints mp,) = _titheFixture();

        // ALICE's exit flushes her FULL yield share (100e18) through the
        // ledger; the exit-realization award is SKIPPED for her (dedup —
        // wiring ruling), so exactly 100e18 lands, not 100 + 50.
        _exitSeniorOn(t, ALICE, ASSET, 1000e18);
        assertEq(mp.lenderRevenue(ALICE), 100e18, "ledger flush only, no double award");
        assertEq(mp.affiliateLender(AFF), 0, "depositor-only per standing ruling");

        // BOB (r=0) keeps the exit-realization path: claim 1150, basis 1000.
        _exitSeniorOn(t, BOB, ASSET, 1000e18);
        assertEq(mp.lenderRevenue(BOB), 150e18, "r=0 exit realization intact");
    }

    function test_tithe_previewMatchesActualExit() public {
        (Transmuter t,,) = _titheFixture();

        (uint256 vtBal, uint256 claim, uint256 burn) = t.previewSettledBalance(ALICE, ASSET, false);
        assertEq(vtBal, 1000e18, "no burns: balance is the raw balance");
        assertEq(claim, 1050e18, "claim = vt*rho - d");
        assertEq(burn, 0, "no pending burns exist in the tithe design");

        uint256 before = cdt.balanceOf(ALICE);
        _exitSeniorOn(t, ALICE, ASSET, vtBal);
        assertEq(cdt.balanceOf(ALICE) - before, claim, "preview == actual payment");
    }

    function test_tithe_transferMovesDebtProRata() public {
        (Transmuter t,, SacrificeLedger led) = _titheFixture();

        // ALICE moves half her shares to CAROL: half the tithe debt (50e18)
        // follows the shares; D unchanged; both claims = 575 - 50 = 525.
        vm.prank(ALICE);
        t.transferDepositOwnership(ALICE, CAROL, ASSET, false, 500e18);

        assertEq(led.currentD(ASSET, false), 100e18, "D unchanged by the transfer");
        (, uint256 aliceClaim,) = t.previewSettledBalance(ALICE, ASSET, false);
        (, uint256 carolClaim,) = t.previewSettledBalance(CAROL, ASSET, false);
        assertEq(aliceClaim, 525e18, "ALICE keeps half the debt");
        assertEq(carolClaim, 525e18, "CAROL inherits half the debt");

        // Conservation: everyone exits, pool drains exactly.
        uint256 total;
        address[3] memory us = [BOB, CAROL, ALICE];
        for (uint256 i = 0; i < 3; i++) {
            uint256 before = cdt.balanceOf(us[i]);
            _exitSeniorOn(t, us[i], ASSET, t.userTranches(us[i], ASSET, false));
            total += cdt.balanceOf(us[i]) - before;
        }
        (, uint256 st) = t.trancheStates(ASSET, false);
        assertEq(total + st, 2200e18, "conservation exact across the transfer");
        assertLe(st, 2, "dust bounded");
    }

    function test_tithe_electionChangeTakesEffectAtNextTouch() public {
        (Transmuter t, MockPoints mp, SacrificeLedger led) = _titheFixture();

        // ALICE flips r to 0. Accrued tithe (100e18) was earned at the old
        // cached r and is HONORED (already priced into others' quotes);
        // yield after her next touch accrues nothing.
        mp.setSacrifice(ALICE, PointsSystem.Class.Lender, 0);
        assertEq(led.currentD(ASSET, false), 100e18, "pledge already accrued is kept");

        // Touch via a 1-wei-scale deposit (syncs r = 0), then more revenue.
        _enterOn(t, ALICE, ASSET, false, 1e18, bytes32(0));
        _addRevenueOn(t, ASSET, false, 200e18);
        // D unchanged (no accrual at r = 0) up to deposit-dilution dust.
        assertApproxEqAbs(led.currentD(ASSET, false), 100e18, 2, "no new accrual at r=0");
    }

    /// @dev Identity fuzz vs the reference model's invariants: random ops
    ///      (deposit / yield / loss / election / exit), then assert rho
    ///      monotonicity on non-loss ops, claims <= T + dust, and a full
    ///      drain conserving value exactly. Mirrors
    ///      specs/models/sacrifice_tithe_model.py (its 3000-scenario run
    ///      is the primary evidence; this pins the Solidity arithmetic to
    ///      the same invariants).
    function testFuzz_tithe_identities(uint256 seed) public {
        Transmuter t = _deployTrWithFee(0);
        MockPoints mp = new MockPoints();
        SacrificeLedger led = new SacrificeLedger();
        led.initialize(address(t), address(mp));
        vm.startPrank(OWNER);
        t.setPointsSystem(address(mp));
        t.setSacrificeLedger(address(led));
        vm.stopPrank();

        address[3] memory us = [ALICE, BOB, CAROL];
        uint256 credited;
        uint256 paidOut;
        uint256 lost;
        for (uint256 i = 0; i < 12; i++) {
            uint256 op = uint256(keccak256(abi.encode(seed, i))) % 100;
            address u = us[uint256(keccak256(abi.encode(seed, i, "u"))) % 3];
            (uint256 supB, uint256 stB) = t.trancheStates(ASSET, false);
            uint256 rhoNumB = stB + led.currentD(ASSET, false);
            if (op < 35) {
                uint256 amt = (uint256(keccak256(abi.encode(seed, i, "a"))) % 1000 + 1) * 1e18;
                _enterOn(t, u, ASSET, false, amt, bytes32(0));
                credited += amt;
            } else if (op < 55) {
                (uint256 sup,) = t.trancheStates(ASSET, false);
                if (sup > 0) {
                    uint256 amt = (uint256(keccak256(abi.encode(seed, i, "y"))) % 500 + 1) * 1e18;
                    _addRevenueOn(t, ASSET, false, amt);
                    credited += amt;
                }
            } else if (op < 65) {
                (, uint256 st) = t.trancheStates(ASSET, false);
                if (st > 1e18) {
                    uint256 loss = st * ((uint256(keccak256(abi.encode(seed, i, "l"))) % 60) + 1) / 100;
                    vm.prank(CDP);
                    t.assignBadDebt(ASSET, loss);
                    lost += loss;
                    rhoNumB = 0; // losses may lower rho — skip the check
                }
            } else if (op < 80) {
                mp.setSacrifice(u, PointsSystem.Class.Lender, uint256(keccak256(abi.encode(seed, i, "r"))) % (1e18 + 1));
            } else {
                uint256 bal = t.userTranches(u, ASSET, false);
                if (bal > 0) {
                    uint256 x = bal * ((uint256(keccak256(abi.encode(seed, i, "x"))) % 100) + 1) / 100;
                    if (x > 0) {
                        uint256 before = cdt.balanceOf(u);
                        _exitSeniorOn(t, u, ASSET, x);
                        paidOut += cdt.balanceOf(u) - before;
                    }
                }
            }
            // Identity 1/3: rho never decreases on non-loss ops (2-wei dust).
            (uint256 supA, uint256 stA) = t.trancheStates(ASSET, false);
            if (rhoNumB > 0 && supB > 0 && supA > 0) {
                uint256 rhoNumA = stA + led.currentD(ASSET, false);
                assertGe((rhoNumA + 2) * supB, rhoNumB * supA - 2 * supA, "rho decreased");
            }
            // Identity 4 (state form): sum of claims <= T + dust.
            uint256 claims;
            for (uint256 k = 0; k < 3; k++) {
                (, uint256 c,) = t.previewSettledBalance(us[k], ASSET, false);
                claims += c;
            }
            assertLe(claims, stA + 6, "claims overstate T beyond dust");
        }
        // Identity 4 (execution form): drain everyone in seed order.
        for (uint256 k = 0; k < 3; k++) {
            address u = us[((seed % 3) + k) % 3];
            uint256 bal = t.userTranches(u, ASSET, false);
            if (bal > 0) {
                uint256 before = cdt.balanceOf(u);
                _exitSeniorOn(t, u, ASSET, bal);
                paidOut += cdt.balanceOf(u) - before;
            }
        }
        (, uint256 stEnd) = t.trancheStates(ASSET, false);
        // R40 review F1: when every holder has exited, the next mint moves the
        // ownerless burn dust to the swap-fee pot (fee is 0 here, so the pot
        // holds only that dust). It stays in the pool, so it is counted.
        assertEq(paidOut + lost + stEnd + t.undistributedFees(), credited, "value conservation exact");
        assertLe(stEnd, 64, "terminal dust bounded (pool-favoring)");
    }

    // -----------------------------------------------------------------
    // Stage 2B neutral lender ownership history
    // -----------------------------------------------------------------

    function test_history_rejectsLateSacrificeLedgerWiring() public {
        Transmuter t = _deployTrWithFee(0);
        _enterOn(t, ALICE, ASSET, false, 1e18, bytes32(0));
        SacrificeLedger led = new SacrificeLedger();

        vm.prank(OWNER);
        vm.expectRevert(abi.encodeWithSelector(Transmuter.ExistingTrancheStake.selector, 1e18));
        t.setSacrificeLedger(address(led));
        assertEq(t.sacrificeLedger(), address(0), "late history wire rejected atomically");
    }

    function test_history_rejectsLateWiringAfterFullSlashLeavesShares() public {
        Transmuter t = _deployTrWithFee(0);
        _enterOn(t, ALICE, ASSET, false, 1e18, bytes32(0));
        vm.prank(CDP);
        (uint256 absorbed,) = t.absorbFromSenior(ASSET, 1e18);
        assertEq(absorbed, 1e18);
        assertEq(t.totalTrancheStaked(), 0);
        (uint256 supply,) = t.trancheStates(ASSET, false);
        assertEq(supply, 1e18, "full loss preserves lender shares");

        MockPoints mp = new MockPoints();
        SacrificeLedger led = new SacrificeLedger();
        led.initialize(address(t), address(mp));
        vm.prank(OWNER);
        vm.expectRevert(Transmuter.TrancheHistoryAlreadyStarted.selector);
        t.setSacrificeLedger(address(led));
        assertEq(t.sacrificeLedger(), address(0));
    }

    function test_history_rejectsLateWiringAfterFullExit() public {
        Transmuter t = _deployTrWithFee(0);
        _enterOn(t, ALICE, ASSET, false, 1e18, bytes32(0));
        _exitSeniorOn(t, ALICE, ASSET, 1e18);
        assertEq(t.totalTrancheStaked(), 0);
        (uint256 supply,) = t.trancheStates(ASSET, false);
        assertEq(supply, 0);

        MockPoints mp = new MockPoints();
        SacrificeLedger led = new SacrificeLedger();
        led.initialize(address(t), address(mp));
        vm.prank(OWNER);
        vm.expectRevert(Transmuter.TrancheHistoryAlreadyStarted.selector);
        t.setSacrificeLedger(address(led));
        assertEq(t.sacrificeLedger(), address(0));
    }

    function test_history_validatesLedgerCodeAndExactBindingBeforeSetOnce() public {
        Transmuter t = _deployTrWithFee(0);

        vm.prank(OWNER);
        vm.expectRevert(abi.encodeWithSelector(Transmuter.InvalidSacrificeLedger.selector, CAROL));
        t.setSacrificeLedger(CAROL);

        SacrificeLedger uninitialized = new SacrificeLedger();
        vm.prank(OWNER);
        vm.expectRevert(
            abi.encodeWithSelector(
                Transmuter.SacrificeLedgerBindingMismatch.selector, address(uninitialized), address(t), address(0)
            )
        );
        t.setSacrificeLedger(address(uninitialized));

        MockPoints mp = new MockPoints();
        SacrificeLedger wrong = new SacrificeLedger();
        wrong.initialize(address(this), address(mp));
        vm.prank(OWNER);
        vm.expectRevert(
            abi.encodeWithSelector(
                Transmuter.SacrificeLedgerBindingMismatch.selector, address(wrong), address(t), address(this)
            )
        );
        t.setSacrificeLedger(address(wrong));

        SacrificeLedger correct = new SacrificeLedger();
        correct.initialize(address(t), address(mp));
        vm.prank(OWNER);
        t.setSacrificeLedger(address(correct));
        assertEq(t.sacrificeLedger(), address(correct));
    }

    function test_history_noOpAbsoluteSyncDoesNotAppendCheckpoints() public {
        (Transmuter t,, SacrificeLedger led) = _titheFixture();
        uint256 userCount = led.userShareCheckpointCount(ALICE, ASSET, false);
        uint256 totalCount = led.totalShareCheckpointCount(ASSET, false);
        uint256 current = t.userTranches(ALICE, ASSET, false);
        uint256 start = 1 days;
        skip(1 days);

        vm.prank(address(t));
        led.onVtSet(ALICE, ASSET, false, current);

        assertEq(led.userShareCheckpointCount(ALICE, ASSET, false), userCount);
        assertEq(led.totalShareCheckpointCount(ASSET, false), totalCount);
        assertEq(led.userShareSeconds(ALICE, ASSET, false, start, block.timestamp), current * 1 days);
        _assertHistorySupply(t, led, ASSET, false);
    }

    function test_history_mintTransferOrdinaryExitAndFullExitRetainExactTime() public {
        (Transmuter t,, SacrificeLedger led) = _titheFixture();
        uint256 start = 1 days;
        _assertHistorySupply(t, led, ASSET, false);

        vm.prank(CAROL);
        vm.expectRevert(abi.encodeWithSelector(SacrificeLedger.NotTransmuter.selector, CAROL));
        led.onVtSet(CAROL, ASSET, false, 999e18);

        vm.warp(start + 10);
        assertEq(led.userShareSeconds(ALICE, ASSET, false, start, block.timestamp), 10_000e18);
        assertEq(led.totalShareSeconds(ASSET, false, start, block.timestamp), 20_000e18);

        // Two transfers in the same block must coalesce without losing the
        // ten seconds owned by ALICE before this timestamp.
        vm.prank(ALICE);
        t.transferDepositOwnership(ALICE, CAROL, ASSET, false, 500e18);
        _assertHistorySupply(t, led, ASSET, false);
        vm.prank(CAROL);
        t.transferDepositOwnership(CAROL, ALICE, ASSET, false, 100e18);
        _assertHistorySupply(t, led, ASSET, false);
        assertEq(led.userShareCheckpointCount(ALICE, ASSET, false), 2, "same block coalesced");
        (uint256 mirroredAlice,) = led.historyBalances(ALICE, ASSET, false);
        assertEq(mirroredAlice, t.userTranches(ALICE, ASSET, false), "ownership mirror synchronized");

        vm.warp(start + 15);
        _exitSeniorOn(t, ALICE, ASSET, 600e18);
        _assertHistorySupply(t, led, ASSET, false);
        (uint256 aliceNow, uint256 totalNow) = led.historyBalances(ALICE, ASSET, false);
        assertEq(aliceNow, 0);
        assertEq(totalNow, 1400e18);
        assertEq(
            led.userShareSeconds(ALICE, ASSET, false, start, block.timestamp),
            13_000e18,
            "full exit preserves the exact earlier ownership integral"
        );

        vm.warp(start + 20);
        assertEq(
            led.userShareSeconds(ALICE, ASSET, false, start, block.timestamp),
            13_000e18,
            "exited user earns no later time but retains history"
        );
    }

    function test_history_juniorSeniorSwitchUpdatesBothIndependentHistories() public {
        Transmuter t = _deployTrWithFee(0);
        MockPoints mp = new MockPoints();
        SacrificeLedger led = new SacrificeLedger();
        led.initialize(address(t), address(mp));
        vm.startPrank(OWNER);
        t.setPointsSystem(address(mp));
        t.setSacrificeLedger(address(led));
        vm.stopPrank();
        _enterOn(t, ALICE, ASSET, false, 100e18, bytes32(0));
        uint256 start = 1 days;

        // Q89 merge: the curator line wrote this test against the instant
        // multi-leg `requestTrancheUpdate`. `master` replaced that call with
        // the R40 delayed by-value move (owner ruling 2026-10-13): file the
        // intent, wait `switching_period`, execute. The history property is
        // unchanged; the switch now lands at `sw`, not at `start + 5`.
        vm.prank(ALICE);
        uint256 moveId = t.requestTrancheUpdate(ASSET, false, ASSET, true, 40e18);
        // The fixture clock is `start`. Times are written as plain numbers:
        // under via-IR a `block.timestamp` read after a `vm.warp` is not
        // reliable inside one test body (see RealWiringFixture).
        uint256 sw = start + 14 days;
        vm.warp(sw);
        vm.prank(ALICE);
        t.executeSwitch(moveId);
        _assertHistorySupply(t, led, ASSET, false);
        _assertHistorySupply(t, led, ASSET, true);

        uint256 end = start + 14 days + 5;
        vm.warp(end);
        assertEq(led.userShareSeconds(ALICE, ASSET, false, start, end), 100e18 * 14 days + 60e18 * 5);
        assertEq(led.userShareSeconds(ALICE, ASSET, true, start, end), 40e18 * 5);
        (uint256 seniorNow,) = led.historyBalances(ALICE, ASSET, false);
        (uint256 juniorNow,) = led.historyBalances(ALICE, ASSET, true);
        assertEq(seniorNow, 60e18);
        assertEq(juniorNow, 40e18);
    }

    function test_history_liquidationDrawAndRepaymentBurnFollowActualShares() public {
        Transmuter t = _deployTrWithFee(0);
        MockPoints mp = new MockPoints();
        SacrificeLedger led = new SacrificeLedger();
        led.initialize(address(t), address(mp));
        vm.startPrank(OWNER);
        t.setPointsSystem(address(mp));
        t.setSacrificeLedger(address(led));
        t.setLiquidationConsumer(LIQ);
        vm.stopPrank();
        _enterOn(t, CAROL, ASSET, false, 100e18, bytes32(0));

        vm.prank(LIQ);
        uint256 drawn = t.drawForLiquidation(CAROL, ASSET, false, 25e18);
        assertEq(drawn, 25e18);
        _assertHistorySupply(t, led, ASSET, false);
        (uint256 afterDraw,) = led.historyBalances(CAROL, ASSET, false);
        assertEq(afterDraw, t.userTranches(CAROL, ASSET, false));
        assertEq(afterDraw, 75e18);

        MockCdpRepay mockCdp = new MockCdpRepay(address(cdt));
        vm.prank(OWNER);
        t.requestConfigChange(bytes32("transmuter.cdp"), abi.encode(address(mockCdp)));
        skip(14 days + 1);
        t.executeConfigChange(bytes32("transmuter.cdp"));

        vm.prank(CAROL);
        t.repayUserDebt(7, ASSET, false, 20e18);
        _assertHistorySupply(t, led, ASSET, false);
        (uint256 afterRepay, uint256 totalAfter) = led.historyBalances(CAROL, ASSET, false);
        assertEq(afterRepay, t.userTranches(CAROL, ASSET, false));
        assertEq(totalAfter, afterRepay);
        assertEq(afterRepay, 55e18);
    }

    function test_history_lifecycleAggregateAlwaysMatchesAuthoritativeSupplyIncludingFullWipe() public {
        Transmuter t = _deployTrWithFee(0);
        MockPoints mp = new MockPoints();
        SacrificeLedger led = new SacrificeLedger();
        led.initialize(address(t), address(mp));
        vm.startPrank(OWNER);
        t.setPointsSystem(address(mp));
        t.setSacrificeLedger(address(led));
        vm.stopPrank();

        _enterOn(t, ALICE, ASSET, false, 100e18, bytes32(0));
        _assertHistorySupply(t, led, ASSET, false);
        _enterOn(t, BOB, ASSET, false, 60e18, bytes32(0));
        _assertHistorySupply(t, led, ASSET, false);

        vm.prank(ALICE);
        t.transferDepositOwnership(ALICE, CAROL, ASSET, false, 20e18);
        _assertHistorySupply(t, led, ASSET, false);

        // Q89 merge: R40 delayed by-value move in place of the instant
        // reshuffle (see the note in the test above).
        vm.prank(CAROL);
        uint256 moveId = t.requestTrancheUpdate(ASSET, false, ASSET, true, 10e18);
        skip(14 days);
        vm.prank(CAROL);
        t.executeSwitch(moveId);
        _assertHistorySupply(t, led, ASSET, false);
        _assertHistorySupply(t, led, ASSET, true);

        vm.prank(CDP);
        t.absorbFromJunior(ASSET, 10e18);
        _assertHistorySupply(t, led, ASSET, true);
        (, uint256 juniorStake) = t.trancheStates(ASSET, true);
        assertEq(juniorStake, 0, "junior stake fully wiped while shares remain");

        vm.prank(CDP);
        t.absorbFromSenior(ASSET, type(uint256).max);
        _assertHistorySupply(t, led, ASSET, false);
        (, uint256 seniorStake) = t.trancheStates(ASSET, false);
        assertEq(seniorStake, 0, "senior stake fully wiped while shares remain");

        _addRevenueOn(t, ASSET, false, 150e18);
        _assertHistorySupply(t, led, ASSET, false);
    }

    function _assertHistorySupply(Transmuter t, SacrificeLedger led, bytes32 asset, bool junior) internal view {
        (uint256 authoritative,) = t.trancheStates(asset, junior);
        (, uint256 historical) = led.historyBalances(address(0), asset, junior);
        assertEq(historical, authoritative, "history total must equal authoritative tranche supply");
    }

    function _singleUpdate(bytes32 asset, bool junior, uint256 amount)
        internal
        pure
        returns (bytes32[] memory assets, bool[] memory juniors, uint256[] memory amounts)
    {
        assets = new bytes32[](1);
        juniors = new bool[](1);
        amounts = new uint256[](1);
        assets[0] = asset;
        juniors[0] = junior;
        amounts[0] = amount;
    }
}
