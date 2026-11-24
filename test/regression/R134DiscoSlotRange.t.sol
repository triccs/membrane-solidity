// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {LtvDisco, IAuctionForLtvDisco} from "../../contracts/LtvDisco.sol";
import {Collateral} from "../../contracts/Collateral.sol";
import {MembraneToken} from "../../contracts/lib/Tokenfactory.sol";
import {MembraneConstants} from "../../contracts/lib/Constants.sol";

contract R134MockAuction is IAuctionForLtvDisco {
    function startMBRNSale(uint256, bytes32, uint256) external {}
}

/// @title  R134_DiscoSlotRange
/// @notice Board defect R134. Owner ruling 2026-11-17 (owner rulings register,
///         "Disco"): "Slot range 1 to 100. No paternal ceiling."
///         `MembraneConstants.MAX_DISCO_SLOT` was 90, so a deposit in slots 91
///         to 100 reverted `InvalidSlot`.
///
///         The REAL LtvDisco and the REAL Collateral. ATOM is a registered
///         genesis asset with the default 90 % listing cap. OSMO is not
///         registered. Every money assertion is an MBRN or CDT balance delta.
///
///         CLASS DETECTOR (N1): `test_R134_everySlotLoop_reachesTheTopSlot`.
///         Every function that walks the slots must reach the highest slot a
///         deposit may enter. It deposits in `MAX_DISCO_SLOT` itself, read
///         from the constant, and drives each walk. A later change to the
///         constant that leaves one loop behind fails it.
///         This suite must stay green.
contract R134DiscoSlotRangeTest is Test {
    LtvDisco internal disco;
    Collateral internal collateral;
    MembraneToken internal mbrn;
    MembraneToken internal cdt;
    R134MockAuction internal auction;

    address internal constant OWNER = address(0xA11CE);
    address internal constant GOV = address(0xB0B);
    address internal constant ALICE = address(0xA1);
    address internal constant BOB = address(0xB2);
    address internal constant ACQ = address(0xACC);
    address internal constant CDP = address(0xCD9);
    address internal constant REVDIST = address(0xDEC);
    address internal constant BUYER = address(0xBEEF);

    bytes32 internal constant ATOM = bytes32("uatom");
    bytes32 internal constant OSMO = bytes32("uosmo");
    uint256 internal constant TOP = MembraneConstants.MAX_DISCO_SLOT;

    function setUp() public {
        vm.warp(1_700_000_000);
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
            affiliateFee: 0,
            maxManagementFee: 25e16
        });
        disco = new LtvDisco(OWNER, GOV, IERC20(address(mbrn)), IERC20(address(cdt)), cfg);
        auction = new R134MockAuction();

        Collateral.AssetParams[] memory genesis = new Collateral.AssetParams[](1);
        genesis[0] = Collateral.AssetParams({
            denom: ATOM,
            temp_ltv: 60e16,
            max_threshold_to_delay: 0,
            oracle_source: address(0),
            enabled: true,
            onboarding_window_end: 0,
            max_ltv_cap: 0 // the 90 % default cap
        });
        collateral = new Collateral(OWNER, GOV, genesis);

        vm.startPrank(OWNER);
        collateral.initialize(address(disco), address(disco));
        address[] memory noQuotes;
        disco.initialize(
            ACQ, address(auction), CDP, address(collateral), address(0), address(0), address(0), address(0),
            noQuotes, REVDIST, address(0), address(0)
        );
        mbrn.grantRole(mbrn.MINTER_ROLE(), OWNER);
        cdt.grantRole(cdt.MINTER_ROLE(), OWNER);
        mbrn.mint(ALICE, 10_000_000e18);
        mbrn.mint(BOB, 10_000_000e18);
        mbrn.mint(address(auction), 10_000_000e18);
        cdt.mint(REVDIST, 10_000_000e18);
        vm.stopPrank();
        vm.prank(ALICE);
        mbrn.approve(address(disco), type(uint256).max);
        vm.prank(BOB);
        mbrn.approve(address(disco), type(uint256).max);
        vm.prank(address(auction));
        mbrn.approve(address(disco), type(uint256).max);
        vm.prank(REVDIST);
        cdt.approve(address(disco), type(uint256).max);
    }

    function _dep(address who, bytes32 asset, uint256 slot, uint256 amount) internal returns (bytes32 key) {
        vm.prank(who);
        key = disco.submitDeposit(asset, slot, amount, address(0), address(0));
    }

    function _slotMbrn(bytes32 asset, uint256 slot) internal view returns (uint256 m) {
        (m,,,) = disco.slotOf(asset, slot);
    }

    // -----------------------------------------------------------------
    // INSTANCE REGRESSION: slots 91 to 100 accept a deposit.
    // Red before the fix: `InvalidSlot(uosmo, 100)`.
    // -----------------------------------------------------------------

    function test_R134_depositInSlot100_isAccepted_andBooked() public {
        uint256 a0 = mbrn.balanceOf(ALICE);
        uint256 d0 = mbrn.balanceOf(address(disco));
        bytes32 key = _dep(ALICE, OSMO, 100, 2_000e18);
        assertEq(a0 - mbrn.balanceOf(ALICE), 2_000e18, "the staker paid 2,000 MBRN");
        assertEq(mbrn.balanceOf(address(disco)) - d0, 2_000e18, "the Disco holds it");
        (uint8 slot,) = disco.depositSlotOf(key);
        assertEq(slot, 100, "the deposit sits in slot 100");
        assertEq(_slotMbrn(OSMO, 100), 2_000e18, "slot 100 holds the stake");
        assertEq(disco.slotBitmap(OSMO), uint256(1) << 100, "bit 100 is set");
        assertEq(disco.ltvWeightedMbrn(OSMO), 100 * 2_000e18, "the LTV numerator counts slot 100");
        assertEq(disco.depositBalanceOf(key), 2_000e18, "the deposit is worth what was paid");
    }

    function test_R134_everySlotFrom91To100_isAccepted() public {
        for (uint256 s = 91; s <= 100; ++s) {
            bytes32 key = _dep(ALICE, OSMO, s, 10e18);
            assertEq(disco.depositBalanceOf(key), 10e18, "deposit booked");
            assertEq(_slotMbrn(OSMO, s), 10e18, "slot holds the stake");
        }
        assertEq(disco.assetTotalMbrn(OSMO), 100e18, "ten deposits of 10 MBRN");
    }

    /// The range ends at 100. Slot 0 and slot 101 are not slots.
    function test_R134_slotZeroAndSlot101_revert() public {
        vm.startPrank(ALICE);
        vm.expectRevert(abi.encodeWithSelector(LtvDisco.InvalidSlot.selector, OSMO, 0));
        disco.submitDeposit(OSMO, 0, 10e18, address(0), address(0));
        vm.expectRevert(abi.encodeWithSelector(LtvDisco.InvalidSlot.selector, OSMO, 101));
        disco.submitDeposit(OSMO, 101, 10e18, address(0), address(0));
        vm.stopPrank();
        assertEq(TOP, 100, "the owner ruled slots 1 to 100");
    }

    /// A move up into slot 100 is accepted too (the same gate).
    function test_R134_moveUpIntoSlot100() public {
        bytes32 key = _dep(ALICE, OSMO, 90, 1_000e18);
        vm.prank(ALICE);
        disco.moveDeposit(key, 100, false);
        (uint8 slot,) = disco.depositSlotOf(key);
        assertEq(slot, 100);
        assertEq(_slotMbrn(OSMO, 90), 0, "slot 90 is empty");
        assertEq(_slotMbrn(OSMO, 100), 1_000e18, "slot 100 holds the stake");
    }

    // -----------------------------------------------------------------
    // CLASS DETECTOR: every slot walk reaches the top slot.
    // -----------------------------------------------------------------

    /// Stake sits in the top slot and in slot 50. Each function that walks
    /// the slots is driven and the top slot's part is asserted on balances.
    /// Attacker direction (N10): a walk that stops under the top slot lets
    /// the top voters vote the highest LTV, take no slash and still be paid
    /// (or, for revenue, leaves their CDT in the contract for nobody).
    function test_R134_everySlotLoop_reachesTheTopSlot() public {
        bytes32 kTop = _dep(ALICE, OSMO, TOP, 1_000e18);
        _dep(BOB, OSMO, 50, 1_000e18);

        // (1) Revenue split: `_distributeRevenue`. The top slot is first-loss,
        //     so it takes the larger share: sqrt(1000) / sqrt(2000) = 70.7 %.
        vm.prank(REVDIST);
        disco.addRevenue(OSMO, 1_000e18);
        uint256 a0 = cdt.balanceOf(ALICE);
        uint256 b0 = cdt.balanceOf(BOB);
        disco.claimRevenueForUser(ALICE, OSMO);
        disco.claimRevenueForUser(BOB, OSMO);
        uint256 aGot = cdt.balanceOf(ALICE) - a0;
        uint256 bGot = cdt.balanceOf(BOB) - b0;
        assertApproxEqAbs(aGot, 707_106781186547524400, 1e9, "the top slot is paid its share");
        assertApproxEqAbs(aGot + bGot, 1_000e18, 1e9, "all revenue is paid out");

        // (2) The view of the same split.
        (uint256[] memory ids, uint256[] memory w) = disco.slotRevenueWeights(OSMO);
        assertEq(ids.length, 2, "both slots are listed");
        assertEq(ids[0], TOP, "the top slot is listed first");
        assertApproxEqAbs(w[0], 707106781186547524, 1e6, "its weight is 70.7 %");

        // (3) MBRN yield: `addDepositTokenRevenue` credits each slot pro rata.
        vm.prank(address(auction));
        disco.addDepositTokenRevenue(OSMO, 200e18);
        assertEq(_slotMbrn(OSMO, TOP), 1_100e18, "the top slot got half the MBRN yield");
        assertEq(_slotMbrn(OSMO, 50), 1_100e18, "slot 50 got the other half");

        // (4) Slash: `sendMBRNForSale` takes from the top slot first.
        vm.prank(CDP);
        disco.queueAuction(OSMO, 600e18);
        uint256 buyer0 = mbrn.balanceOf(BUYER);
        vm.prank(address(auction));
        disco.sendMBRNForSale(OSMO, 600e18, BUYER);
        vm.prank(address(auction));
        disco.clearBadDebtFreeze(OSMO, 600e18);
        assertEq(mbrn.balanceOf(BUYER) - buyer0, 600e18, "the buyer received the MBRN");
        assertEq(_slotMbrn(OSMO, TOP), 500e18, "the whole slash came out of the top slot");
        assertEq(_slotMbrn(OSMO, 50), 1_100e18, "slot 50 lost nothing");
        assertEq(disco.depositBalanceOf(kTop), 500e18, "the top staker carries the loss");

        // (5) Exit from the top slot pays the slot's rate.
        vm.prank(ALICE);
        bytes32 req = disco.requestUnstake(kTop, 1_000e18);
        vm.warp(block.timestamp + 14 days);
        uint256 m0 = mbrn.balanceOf(ALICE);
        disco.completeUnstake(req);
        assertEq(mbrn.balanceOf(ALICE) - m0, 500e18, "the top staker leaves with what the slash left");
        assertEq(disco.slotBitmap(OSMO), uint256(1) << 50, "only slot 50 is occupied");
    }

    // -----------------------------------------------------------------
    // What slot 100 can NOT do: the reading stays under the caps.
    // -----------------------------------------------------------------

    /// All stake votes 100 %. The reading the Disco gives is still 90 %
    /// (`MAX_LTV_HARD_CAP`, `LtvDisco.targetAverageLTV`), and Collateral
    /// clamps to the asset's listing cap. So slot 100 lets nobody borrow
    /// above the caps that exist today.
    function test_R134_allStakeInSlot100_readingStaysAtTheHardCap() public {
        _dep(ALICE, OSMO, 100, 5_000e18);
        assertEq(disco.targetAverageLTV(OSMO), MembraneConstants.MAX_LTV_HARD_CAP, "OSMO target clamps at 90 %");

        _dep(ALICE, ATOM, 100, 5_000e18);
        assertEq(disco.targetAverageLTV(ATOM), MembraneConstants.MAX_LTV_HARD_CAP, "ATOM target clamps at 90 %");
        // The applied reading glides at most 5 pp per 14 days. After a year it
        // has reached the clamp and stops there.
        vm.warp(block.timestamp + 365 days);
        assertEq(disco.queryAverageLTV(ATOM), MembraneConstants.MAX_LTV_HARD_CAP, "the reading stops at 90 %");
        assertLe(collateral.targetMaxLTV(ATOM), MembraneConstants.MAX_LTV_HARD_CAP, "Collateral takes at most 90 %");
    }

    /// An owner-made queue still bounds the slots of its asset.
    function test_R134_queueBand_stillRejectsSlotsAboveIt() public {
        vm.prank(OWNER);
        disco.createQueue(OSMO, 50e16, 96e16);
        vm.startPrank(ALICE);
        disco.submitDeposit(OSMO, 96, 10e18, address(0), address(0));
        vm.expectRevert(abi.encodeWithSelector(LtvDisco.InvalidSlot.selector, OSMO, 97));
        disco.submitDeposit(OSMO, 97, 10e18, address(0), address(0));
        vm.expectRevert(abi.encodeWithSelector(LtvDisco.InvalidSlot.selector, OSMO, 100));
        disco.submitDeposit(OSMO, 100, 10e18, address(0), address(0));
        vm.stopPrank();
    }

    // -----------------------------------------------------------------
    // Worst-case gas of every slot walk: every slot 1..MAX_DISCO_SLOT holds
    // stake. Run on the old constant (90) and on the new one (100).
    // -----------------------------------------------------------------

    function _fillEverySlot(bytes32 asset) internal {
        for (uint256 s = 1; s <= TOP; ++s) {
            _dep(ALICE, asset, s, 100e18);
        }
    }

    function test_R134_gas_worstCase_everySlotOccupied() public {
        _fillEverySlot(OSMO);
        emit log_named_uint("R134GAS|occupied slots", TOP);

        vm.prank(REVDIST);
        uint256 g = gasleft();
        disco.addRevenue(OSMO, 1_000e18);
        emit log_named_uint("R134GAS|addRevenue (_distributeRevenue)", g - gasleft());

        g = gasleft();
        disco.slotRevenueWeights(OSMO);
        emit log_named_uint("R134GAS|slotRevenueWeights (view)", g - gasleft());

        vm.prank(address(auction));
        g = gasleft();
        disco.addDepositTokenRevenue(OSMO, 1_000e18);
        emit log_named_uint("R134GAS|addDepositTokenRevenue", g - gasleft());

        g = gasleft();
        disco.targetAverageLTV(OSMO);
        emit log_named_uint("R134GAS|targetAverageLTV (view, no loop)", g - gasleft());

        // The slash that walks every slot: sell all MBRN but 1 wei, so each
        // slot is emptied and wiped on the way down.
        uint256 total = disco.assetTotalMbrn(OSMO);
        vm.prank(CDP);
        disco.queueAuction(OSMO, total - 1);
        vm.prank(address(auction));
        g = gasleft();
        disco.sendMBRNForSale(OSMO, total - 1, BUYER);
        uint256 used = g - gasleft();
        emit log_named_uint("R134GAS|sendMBRNForSale (slash through every slot)", used);
        // EIP-7825 caps one transaction at 16,777,216 gas.
        assertLt(used, 16_777_216 / 2, "the full slash walk fits in half a transaction");
    }
}
