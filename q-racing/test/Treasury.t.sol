// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

// TREASURY regression (DEFAULT profile). Owner rulings 2026-09-27: every
// q-racing CDT fee became the same nominal USDC (6 decimals) paid to the
// Treasury; crank() parks idle USDC in a SET-ONCE sink (the Transmuter
// seniority adapter in production — mocked here); harvestYield() moves the
// position's yield into the weekly pot, which the Monday daily finishers split.

import {Test} from "forge-std/Test.sol";
import {TrackManager} from "../src/TrackManager.sol";
import {QRaceEngine} from "../src/QRaceEngine.sol";
import {PocketGP} from "../src/PocketGP.sol";
import {PetNFT} from "../src/PetNFT.sol";
import {Genesis} from "../src/Genesis.sol";
import {WorldCampaign, IPetNFTView} from "../src/WorldCampaign.sol";
import {Treasury, ITreasurySink} from "../src/Treasury.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {TrackData} from "../script/TrackData.sol";
import {MockUSDC} from "../src/MockUSDC.sol";

/// Mock sink: pulls deposits; `accrue` simulates yield the next claim pays out.
contract MockSink is ITreasurySink {
    MockUSDC public immutable usdc;
    uint256 public principal;
    uint256 public pendingYield;
    constructor(MockUSDC u) { usdc = u; }
    function deposit(uint256 a) external { usdc.transferFrom(msg.sender, address(this), a); principal += a; }
    function accrue(uint256 y) external { usdc.mint(address(this), y); pendingYield += y; }
    function claimYield() external returns (uint256 y) { y = pendingYield; pendingYield = 0; usdc.transfer(msg.sender, y); }
}

contract TreasuryTest is Test {
    MockUSDC usdc;
    MockSink sink;
    Treasury tr;
    address constant RECORDER = address(0x7EC0);
    address alice = address(0xA11CE);
    address bob = address(0xB0B);
    address carol = address(0xCA201);

    // 2027-01-04 00:00:00 UTC is a Monday (day 20822: (20822+3)%7 == 0).
    uint256 constant MONDAY = 20822 days;

    function setUp() public {
        usdc = new MockUSDC();
        tr = new Treasury(IERC20(address(usdc)));
        sink = new MockSink(usdc);
        tr.setRecorder(RECORDER);
    }

    // ---------------------------------------------------------- calendar
    function test_calendar() public view {
        assertTrue(tr.isMonday(MONDAY), "2027-01-04 is a Monday");
        assertTrue(tr.isMonday(MONDAY + 1 days - 1));
        assertFalse(tr.isMonday(MONDAY + 1 days), "Tuesday");
        assertFalse(tr.isMonday(MONDAY - 1), "Sunday");
        assertEq(tr.weekOf(MONDAY), tr.weekOf(MONDAY + 6 days + 23 hours), "Mon..Sun one week");
        assertEq(tr.weekOf(MONDAY) + 1, tr.weekOf(MONDAY + 7 days));
        assertEq(tr.mondayEnd(tr.weekOf(MONDAY)), MONDAY + 1 days);
    }

    // ------------------------------------------------------------- crank
    function test_crank_revertsBeforeSink_depositsAfter() public {
        usdc.mint(address(tr), 5e6);
        vm.expectRevert(Treasury.SinkUnset.selector);
        tr.crank();
        vm.expectRevert(Treasury.SinkUnset.selector);
        tr.harvestYield();

        vm.prank(alice);
        vm.expectRevert(Treasury.NotOwner.selector);
        tr.setSink(sink);
        tr.setSink(sink);
        vm.expectRevert(Treasury.AlreadySet.selector);
        tr.setSink(ITreasurySink(address(0xdead)));

        vm.prank(carol); // permissionless
        uint256 moved = tr.crank();
        assertEq(moved, 5e6);
        assertEq(sink.principal(), 5e6, "idle USDC parked in the sink");
        assertEq(usdc.balanceOf(address(tr)), 0);
        vm.expectRevert(Treasury.NothingToCrank.selector);
        tr.crank();
    }

    // ---------------------------------------------- weekly Monday pot
    function _enter(uint256 carId, address payee) internal returns (bool) {
        vm.prank(RECORDER);
        return tr.recordDailyFinisher(carId, payee);
    }

    function test_mondayFinishers_splitYield_pullClaim() public {
        tr.setSink(sink);
        vm.warp(MONDAY + 10 hours);
        uint32 w = tr.weekOf(block.timestamp);
        assertTrue(_enter(1, alice));
        assertTrue(_enter(2, bob));
        assertTrue(_enter(3, carol));
        assertFalse(_enter(1, alice), "one entry per bud per week (no double-count)");
        (uint32 n,,) = tr.weekInfo(w);
        assertEq(n, 3);

        // yield accrues and is harvested (permissionless)
        sink.accrue(10e6 + 1);
        vm.prank(carol);
        tr.harvestYield();
        assertEq(tr.unassigned(), 10e6 + 1);
        assertEq(tr.reserved(), 10e6 + 1);

        // pot is reserved: crank never re-deposits it
        vm.expectRevert(Treasury.NothingToCrank.selector);
        tr.crank();

        // cannot close/claim while the Monday is still open
        vm.expectRevert(Treasury.WeekOpen.selector);
        tr.claim(w, 1);

        vm.warp(MONDAY + 1 days);
        uint256 a = tr.claim(w, 1);
        // 10_000_001 / 3 = 3_333_333, dust 2 carries
        assertEq(a, 3_333_333);
        assertEq(usdc.balanceOf(alice), 3_333_333, "paid to the recorded finisher");
        assertEq(tr.unassigned(), 2, "dust carries to next week");
        vm.expectRevert(Treasury.AlreadyClaimed.selector);
        tr.claim(w, 1);
        vm.prank(alice); // anyone may trigger; payee is fixed
        tr.claim(w, 2);
        assertEq(usdc.balanceOf(bob), 3_333_333);
        tr.claim(w, 3);
        assertEq(usdc.balanceOf(carol), 3_333_333);
        assertEq(tr.reserved(), 2, "only the carried dust stays reserved");
        vm.expectRevert(Treasury.NotEntered.selector);
        tr.claim(w, 4);
    }

    function test_nonMondayDaily_doesNotEnter() public {
        vm.warp(MONDAY + 1 days + 5 hours); // Tuesday
        assertFalse(_enter(7, alice), "Tuesday daily is not a pot entry");
        (uint32 n,,) = tr.weekInfo(tr.weekOf(block.timestamp));
        assertEq(n, 0);
        vm.expectRevert(Treasury.NotRecorder.selector);
        tr.recordDailyFinisher(7, alice);
    }

    function test_nobodyFinishes_potCarries() public {
        tr.setSink(sink);
        vm.warp(MONDAY + 1 hours);
        uint32 w0 = tr.weekOf(block.timestamp);
        sink.accrue(9e6);
        tr.harvestYield();
        vm.warp(MONDAY + 1 days);
        tr.closeWeek(w0); // nobody entered
        assertEq(tr.unassigned(), 9e6, "empty week: the pot carries");
        // next Monday: one finisher takes the carried pot
        vm.warp(MONDAY + 7 days + 1 hours);
        uint32 w1 = tr.weekOf(block.timestamp);
        _enter(42, alice);
        vm.warp(MONDAY + 8 days);
        tr.claim(w1, 42);
        assertEq(usdc.balanceOf(alice), 9e6);
    }

    // ------------------------------------------------ fee flows (USDC)
    function test_feeFlows_landInTreasury_inUsdc() public {
        TrackManager tm = new TrackManager();
        QRaceEngine engine = new QRaceEngine(tm);
        PocketGP game = new PocketGP(engine, tm, IERC20(address(usdc)));
        PetNFT petNFT = new PetNFT(address(game));
        game.setPetNFT(petNFT);
        game.setTreasury(address(tr));
        engine.setGame(address(game));
        Genesis genesis = new Genesis(engine, game, IERC20(address(usdc)), address(tr));
        game.setGenesis(address(genesis));
        engine.setCaller(address(genesis), true);
        WorldCampaign wc = new WorldCampaign(engine, IPetNFTView(address(petNFT)), IERC20(address(usdc)), address(tr));
        engine.setCaller(address(wc), true);
        engine.setCaller(address(this), true);
        (uint8 w, uint8 h, bytes memory tiles) = TrackData.ROOKIE();
        uint256 r0 = tm.addTrack(w, h, tiles);
        uint256[] memory rungs = new uint256[](1);
        rungs[0] = r0;
        (uint8 pw, uint8 ph, bytes memory pt) = TrackData.ROOKIE_PAVED();
        uint32 w1 = wc.registerWorld(rungs, tm.addTrack(pw, ph, pt), true);
        engine.setBrainKind(0xABC, 0, 1);
        genesis.setStarterLine(0, 0xABC);

        usdc.mint(address(this), 100e6);
        usdc.approve(address(game), type(uint256).max);
        usdc.approve(address(genesis), type(uint256).max);
        usdc.approve(address(wc), type(uint256).max);

        assertEq(game.petPrice(), 3e6);
        game.createPet("hatch");
        assertEq(usdc.balanceOf(address(tr)), 3e6, "hatch: 3 USDC");
        uint256 id = genesis.mintStarter(0);
        assertEq(usdc.balanceOf(address(tr)), 6e6, "starter: 3 USDC");
        wc.budFromPet(w1, 0, id, 5);
        assertEq(usdc.balanceOf(address(tr)), 7e6, "bud: 1 USDC");
        wc.trial(w1, 0);
        assertEq(usdc.balanceOf(address(tr)), 7e6, "Trials are free forever");
        assertEq(usdc.balanceOf(address(this)), 93e6);
    }
}
