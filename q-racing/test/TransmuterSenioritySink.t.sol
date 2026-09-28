// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

// TransmuterSenioritySink — the Treasury's live sink adapter, against a MOCK
// Transmuter that mirrors contracts/Transmuter.sol's untranched (GLOBAL SENIOR)
// path and share math after the 2026-09-27 change:
//   * enterVault with EMPTY tranche arrays credits key bytes32(max), senior;
//   * tranche value is in CDT units: funds = fundsCdt + fundsPaired * 1e12;
//   * shares: first deposit 1:1, else amt * supply / staked;
//   * exitVault(PAIRED) pays floor(stake / 1e12) USDC;
//   * claimRefill(GS) pays the holder's CDT refill.
// Owner ruling 2026-09-27: "untranched" = GLOBAL SENIOR on every asset.

import {Test} from "forge-std/Test.sol";
import {Treasury} from "../src/Treasury.sol";
import {TransmuterSenioritySink, ITransmuterVault} from "../src/TransmuterSenioritySink.sol";
import {MockUSDC} from "../src/MockUSDC.sol";
import {MockCDT} from "../src/MockCDT.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

contract MockTransmuter {
    bytes32 internal constant GS = bytes32(type(uint256).max);
    uint256 public constant pairedScale = 1e12;
    MockUSDC public immutable usdc;
    MockCDT internal immutable _cdt;
    uint256 public staked; // CDT units
    uint256 public supply;
    mapping(address => uint256) public shares;
    mapping(address => uint256) public refillOwed;
    uint256 public enterCalls;
    address public lastRecipient;

    constructor(MockUSDC u, MockCDT c) {
        usdc = u;
        _cdt = c;
    }

    function enterVault(
        address recipient,
        uint256 fundsCdt,
        uint256 fundsPaired,
        bytes32[] calldata a,
        bool[] calldata j,
        uint256[] calldata amt,
        bytes32
    ) external {
        require(a.length == 0 && j.length == 0 && amt.length == 0, "untranched only");
        uint256 funds = fundsCdt + fundsPaired * pairedScale;
        require(funds > 0, "zero");
        if (fundsPaired > 0) usdc.transferFrom(msg.sender, address(this), fundsPaired);
        if (fundsCdt > 0) _cdt.transferFrom(msg.sender, address(this), fundsCdt);
        uint256 sh = supply == 0 || staked == 0 ? funds : funds * supply / staked;
        staked += funds;
        supply += sh;
        shares[recipient] += sh;
        enterCalls++;
        lastRecipient = recipient;
    }

    function exitVault(
        address user,
        address recipient,
        bytes32[] calldata a,
        bool[] calldata j,
        uint256[] calldata vt,
        uint8 withdrawAs
    ) external {
        require(user == msg.sender && withdrawAs == 2, "auth/paired");
        require(a.length == 1 && a[0] == GS && !j[0], "GS senior");
        uint256 stake = vt[0] * staked / supply;
        shares[user] -= vt[0];
        supply -= vt[0];
        staked -= stake;
        usdc.transfer(recipient, stake / pairedScale);
    }

    function cdt() external view returns (address) {
        return address(_cdt);
    }

    function userTranches(address user, bytes32 asset, bool junior) external view returns (uint256) {
        return asset == GS && !junior ? shares[user] : 0;
    }

    function userStakeCdt(address user, bytes32 asset, bool junior) external view returns (uint256) {
        if (asset != GS || junior || supply == 0) return 0;
        return shares[user] * staked / supply;
    }

    function claimRefill(bytes32 asset) external returns (uint256 paid) {
        require(asset == GS, "GS");
        paid = refillOwed[msg.sender];
        refillOwed[msg.sender] = 0;
        if (paid > 0) _cdt.transfer(msg.sender, paid);
    }

    /// Senior revenue landing on the global senior tranche (share price up),
    /// backed by USDC so a PAIRED exit can pay it.
    function addRevenue(uint256 cdtUnits) external {
        usdc.mint(address(this), cdtUnits / pairedScale);
        staked += cdtUnits;
    }

    /// A global-senior haircut, later refilled in CDT to `holder`.
    function haircut(uint256 cdtUnits, address holder, uint256 refill) external {
        staked -= cdtUnits;
        refillOwed[holder] += refill; // CDT pre-funded by the test (MockCDT mint is game-gated)
    }
}

contract TransmuterSenioritySinkTest is Test {
    bytes32 constant GS = bytes32(type(uint256).max);
    MockUSDC usdc;
    MockCDT cdt;
    MockTransmuter tx_;
    Treasury tr;
    TransmuterSenioritySink sink;

    function setUp() public {
        usdc = new MockUSDC();
        cdt = new MockCDT();
        tx_ = new MockTransmuter(usdc, cdt);
        tr = new Treasury(IERC20(address(usdc)));
        sink = new TransmuterSenioritySink(ITransmuterVault(address(tx_)), IERC20(address(usdc)), address(tr));
        tr.setSink(sink);
    }

    function test_crank_entersUntranchedGlobalSenior() public {
        usdc.mint(address(tr), 10e6 + 1);
        tr.crank();
        assertEq(tx_.enterCalls(), 1, "one untranched entry, no asset list");
        assertEq(tx_.lastRecipient(), address(sink), "position held by the Treasury's adapter");
        assertEq(sink.principal(), (10e6 + 1) * 1e12, "principal in CDT units");
        assertEq(tx_.userStakeCdt(address(sink), GS, false), (10e6 + 1) * 1e12);
        assertEq(sink.pairedScale(), 1e12);
        assertEq(address(sink.cdt()), address(cdt), "CDT derived from the Transmuter");
    }

    function test_harvest_exitsOnlyAppreciation() public {
        usdc.mint(address(tr), 9e6);
        tr.crank();
        tx_.addRevenue(3e18); // $3 of senior revenue on the global position
        uint256 got = tr.harvestYield();
        assertApproxEqAbs(got, 3e6, 1, "yield = appreciation over principal, in USDC");
        assertEq(tr.unassigned(), got, "into the Monday pot");
        assertGe(tx_.userStakeCdt(address(sink), GS, false), sink.principal(), "principal never dipped");
        assertEq(tr.harvestYield(), 0, "nothing more to harvest");
    }

    /// Repeated cranks top the same single position up.
    function test_repeatedCranksTopUpOnePosition() public {
        usdc.mint(address(tr), 5e6);
        tr.crank();
        usdc.mint(address(tr), 7e6);
        tr.crank();
        assertEq(tx_.enterCalls(), 2);
        assertEq(sink.principal(), 12e18);
        assertEq(tx_.userStakeCdt(address(sink), GS, false), 12e18);
    }

    /// Under water after a haircut: no yield; the CDT refill is re-entered
    /// without raising principal, and yield resumes only above principal.
    function test_haircutThenRefillReinvested() public {
        usdc.mint(address(tr), 10e6);
        tr.crank();
        tx_.haircut(2e18, address(sink), 2e18);
        assertEq(tr.harvestYield(), 0, "below principal: no yield");
        cdt.mint(address(tx_), 2e18); // RevDist's recap lands in the Transmuter
        assertEq(sink.reinvestRefill(), 2e18);
        assertEq(sink.principal(), 10e18, "principal unchanged by the refill");
        assertEq(tx_.userStakeCdt(address(sink), GS, false), 10e18, "value restored");
        assertEq(sink.reinvestRefill(), 0, "idempotent");
    }

    function test_onlyTreasury() public {
        vm.expectRevert(TransmuterSenioritySink.NotTreasury.selector);
        sink.deposit(1);
        vm.expectRevert(TransmuterSenioritySink.NotTreasury.selector);
        sink.claimYield();
    }
}
