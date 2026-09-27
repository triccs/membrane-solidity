// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

// TransmuterSenioritySink — the Treasury's live sink adapter, against a MOCK
// Transmuter that mirrors contracts/Transmuter.sol's enterVault / exitVault /
// userTranches / userStakeCdt ABI and share math (stake = vt * total_staked /
// vault_token_supply; first deposit 1:1). Owner ruling 2026-09-27: "untranched"
// = FULLY SENIOR on every tranche asset — the adapter splits each deposit
// equally across the listed assets, junior=false for all.

import {Test} from "forge-std/Test.sol";
import {Treasury} from "../src/Treasury.sol";
import {TransmuterSenioritySink, ITransmuterVault} from "../src/TransmuterSenioritySink.sol";
import {MockUSDC} from "../src/MockUSDC.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

contract MockTransmuter {
    MockUSDC public immutable usdc;
    struct TS { uint256 staked; uint256 supply; }
    mapping(bytes32 => mapping(bool => TS)) public ts;
    mapping(address => mapping(bytes32 => mapping(bool => uint256))) public userTranches;
    // last enterVault call, for shape assertions
    bytes32[] public lastAssets;
    bool[] public lastJunior;
    uint256[] public lastAmounts;
    address public lastRecipient;

    constructor(MockUSDC u) { usdc = u; }

    function enterVault(
        address recipient, uint256 fundsCdt, uint256 fundsPaired,
        bytes32[] calldata a, bool[] calldata j, uint256[] calldata amt, bytes32
    ) external {
        require(fundsCdt == 0 && a.length > 0, "shape");
        uint256 sum;
        for (uint256 i; i < a.length; i++) sum += amt[i];
        require(sum == fundsPaired, "sum");
        usdc.transferFrom(msg.sender, address(this), fundsPaired);
        delete lastAssets; delete lastJunior; delete lastAmounts;
        lastRecipient = recipient;
        for (uint256 i; i < a.length; i++) {
            TS storage t = ts[a[i]][j[i]];
            uint256 sh = t.supply == 0 || t.staked == 0 ? amt[i] : amt[i] * t.supply / t.staked;
            t.staked += amt[i];
            t.supply += sh;
            userTranches[recipient][a[i]][j[i]] += sh;
            lastAssets.push(a[i]); lastJunior.push(j[i]); lastAmounts.push(amt[i]);
        }
    }

    function exitVault(
        address user, address recipient, bytes32[] calldata a, bool[] calldata j, uint256[] calldata vt, uint8 withdrawAs
    ) external {
        require(user == msg.sender && withdrawAs == 2, "auth/paired");
        for (uint256 i; i < a.length; i++) {
            TS storage t = ts[a[i]][j[i]];
            uint256 stake = vt[i] * t.staked / t.supply;
            userTranches[user][a[i]][j[i]] -= vt[i];
            t.supply -= vt[i];
            t.staked -= stake;
            usdc.transfer(recipient, stake);
        }
    }

    function userStakeCdt(address user, bytes32 asset, bool junior) external view returns (uint256) {
        TS storage t = ts[asset][junior];
        return t.supply == 0 ? 0 : userTranches[user][asset][junior] * t.staked / t.supply;
    }

    /// Simulate revenue landing on a SENIOR tranche (share price up).
    function addRevenue(bytes32 asset, uint256 amt) external {
        usdc.mint(address(this), amt);
        ts[asset][false].staked += amt;
    }

    function lastLen() external view returns (uint256) { return lastAssets.length; }
}

contract TransmuterSenioritySinkTest is Test {
    MockUSDC usdc;
    MockTransmuter tx_;
    Treasury tr;
    TransmuterSenioritySink sink;
    bytes32 constant A = keccak256("ETH");
    bytes32 constant B = keccak256("WBTC");
    bytes32 constant C = keccak256("OSMO");

    function setUp() public {
        usdc = new MockUSDC();
        tx_ = new MockTransmuter(usdc);
        tr = new Treasury(IERC20(address(usdc)));
        bytes32[] memory assets = new bytes32[](3);
        assets[0] = A; assets[1] = B; assets[2] = C;
        sink = new TransmuterSenioritySink(ITransmuterVault(address(tx_)), IERC20(address(usdc)), address(tr), assets);
        tr.setSink(sink);
    }

    function test_crank_entersFullySenior_equalSplit() public {
        usdc.mint(address(tr), 10e6 + 1);
        tr.crank();
        assertEq(tx_.lastLen(), 3, "one entry per listed tranche asset");
        assertEq(tx_.lastRecipient(), address(sink), "position held by the Treasury's adapter");
        uint256 sum;
        for (uint256 i; i < 3; i++) {
            assertFalse(tx_.lastJunior(i), "SENIOR on every asset");
            sum += tx_.lastAmounts(i);
        }
        assertEq(tx_.lastAmounts(0), 3_333_333, "equal split");
        assertEq(tx_.lastAmounts(1), 3_333_333, "equal split");
        assertEq(tx_.lastAmounts(2), 3_333_335, "last absorbs the remainder");
        assertEq(sum, 10e6 + 1);
        assertEq(sink.principal(A) + sink.principal(B) + sink.principal(C), 10e6 + 1);
    }

    function test_harvest_exitsOnlyAppreciation() public {
        usdc.mint(address(tr), 9e6);
        tr.crank();
        tx_.addRevenue(A, 3e6); // only A's senior tranche earns
        uint256 got = tr.harvestYield();
        assertApproxEqAbs(got, 3e6, 2, "yield = appreciation over principal");
        assertEq(tr.unassigned(), got, "into the Monday pot");
        // principal untouched (floor rounding never dips it)
        assertGe(tx_.userStakeCdt(address(sink), A, false), 3e6);
        assertEq(tx_.userStakeCdt(address(sink), B, false), 3e6);
        // nothing more to harvest
        assertEq(tr.harvestYield(), 0);
    }

    function test_onlyTreasury() public {
        vm.expectRevert(TransmuterSenioritySink.NotTreasury.selector);
        sink.deposit(1);
        vm.expectRevert(TransmuterSenioritySink.NotTreasury.selector);
        sink.claimYield();
    }
}
