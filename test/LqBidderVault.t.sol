// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {TransmuterTest} from "./Transmuter.t.sol";
import {Transmuter} from "../contracts/Transmuter.sol";
import {LiqQueue} from "../contracts/LiqQueue.sol";
import {LiquidationEscrow} from "../contracts/LiquidationEscrow.sol";
import {LqProfileRegistry} from "../contracts/LqProfileRegistry.sol";
import {TranchePotAdapter} from "../contracts/TranchePotAdapter.sol";
import {MembraneToken} from "../contracts/lib/Tokenfactory.sol";
import {LqBidderVault} from "../contracts/vaults/rulevaults/LqBidderVault.sol";
import {ICuratorRegistryLite} from "../contracts/vaults/rulevaults/LqBidderVault.sol";

/// @dev Minimal listed-curator-registry stand-in for the payment surface the
///      LqBidderVault pushes to (isListed / recordPayment / setAum / declareRate).
contract MockLiteRegistry is ICuratorRegistryLite {
    mapping(address => bool) public listed;
    mapping(address => uint256) public recorded;
    mapping(address => uint256) public aum;
    mapping(address => uint256) public declared;

    function setListed(address v, bool b) external {
        listed[v] = b;
    }

    function isListed(address v) external view returns (bool) {
        return listed[v];
    }

    function recordPayment(address v, uint256 amt) external {
        require(listed[v], "not listed");
        recorded[v] += amt;
    }

    function setAum(uint256 a) external {
        aum[msg.sender] = a;
    }

    function declareRate(address v, uint256 r) external {
        declared[v] = r;
    }
}

/// @title  LqBidderVault (W7 Template 2) — tranche/LQ auto-compounder
/// @notice Rides the FROZEN Transmuter: the wrapper IS the depositing user
///         (HP-49). Tests: deposit → enterVault; elect toggles the rule tier
///         ladder; addRevenue share-rate appreciation flows to depositor NAV;
///         withdraw exits pro-rata; protocol % paid + recorded.
contract LqBidderVaultTest is TransmuterTest {
    LqProfileRegistry internal reg;
    TranchePotAdapter internal adapter;
    MockLiteRegistry internal curReg;
    LqBidderVault internal vault;
    LiqQueue internal q;
    LiquidationEscrow internal esc;
    MembraneToken internal coll;

    uint256 internal constant PROTOCOL_RATE = 1e17; // 10%

    function setUp() public override {
        super.setUp();

        // Wire the transmuter's LQ registry AND the real LiqQueue the wrapper's
        // own bids live in — both are required before `toggleLqBid` works.
        reg = new LqProfileRegistry(OWNER, GOV);
        adapter = new TranchePotAdapter(address(cdt), address(tr));
        coll = new MembraneToken("ETHC", "ETHC", OWNER);

        LiqQueue.Config memory qcfg = LiqQueue.Config({
            positionsContract: address(0),
            osmosisProxyContract: address(0),
            waitingPeriod: 1 days,
            bidAsset: IERC20(address(0)),
            minimumBid: 1_000,
            maximumWaitingBids: 4
        });
        esc = new LiquidationEscrow(IERC20(address(cdt)), address(this));
        q = new LiqQueue(OWNER, GOV, IERC20(address(cdt)), qcfg, address(esc));
        esc.setQueue(address(q));

        vm.startPrank(OWNER);
        q.initialize(address(0xF0F0));
        q.addQueue(ASSET, 3, 1_000_000e18, IERC20(address(coll)));
        reg.initialize(address(adapter));
        reg.setLiquidator(address(q));
        reg.setVirtualSeeder(address(tr));
        tr.setLqRegistry(address(reg));
        tr.setLiquidationConsumer(address(q));
        q.setLqBackstop(address(reg), address(tr));
        vm.stopPrank();

        curReg = new MockLiteRegistry();

        // Tier ladder: 60% tier-1, 40% tier-2 (immutable at construction).
        uint256[] memory tiers = new uint256[](2);
        uint256[] memory weights = new uint256[](2);
        tiers[0] = 1;
        tiers[1] = 2;
        weights[0] = 6e17;
        weights[1] = 4e17;

        vault = new LqBidderVault(
            LqBidderVault.Params({
                transmuter: address(tr),
                cdt: address(cdt),
                trancheAsset: ASSET, // "eth", a registered collateral; SENIOR side
                junior: false,
                registry: address(curReg),
                revenueDistributor: REVDIST,
                protocolRateWad: PROTOCOL_RATE,
                name: "lqbCDT",
                symbol: "lqbCDT",
                tiers: tiers,
                weights: weights
            })
        );
        curReg.setListed(address(vault), true);

        // Fund the test contract (for addRevenue) + depositors already funded
        // by TransmuterTest.setUp (ALICE/BOB have 1e24 CDT each).
        vm.prank(OWNER);
        cdt.mint(address(this), 1_000_000e18);
    }

    function _deposit(address user, uint256 amount) internal {
        vm.startPrank(user);
        cdt.approve(address(vault), amount);
        vault.deposit(amount, user);
        vm.stopPrank();
    }

    function _addRevenue(uint256 amount) internal {
        cdt.approve(address(tr), amount);
        tr.addRevenue(ASSET, false, amount);
    }

    // ================================================================
    // deposit → enterVault
    // ================================================================

    function test_deposit_entersTrancheAsTheUser() public {
        _deposit(ALICE, 1_000e18);

        // The wrapper holds the tranche stake (HP-49: the wrapper IS the user).
        assertEq(vault.trancheShares(), 1_000e18, "vault holds senior shares");
        assertEq(tr.userTranches(address(vault), ASSET, false), 1_000e18);
        // NAV == staked value at the (1:1) share rate.
        assertApproxEqAbs(vault.totalAssets(), 1_000e18, 1, "NAV == deposit");
        assertGt(vault.balanceOf(ALICE), 0, "depositor got shares");
    }

    // ================================================================
    // elect toggles the rule tier ladder
    // ================================================================

    function test_elect_togglesRuleLadder() public {
        _deposit(ALICE, 1_000e18);

        vault.elect(); // permissionless

        // 60/40 split of the pooled 1000 shares.
        assertEq(tr.lqElected(address(vault), ASSET, false, ASSET, 1), 600e18, "tier-1 = 60%");
        assertEq(tr.lqElected(address(vault), ASSET, false, ASSET, 2), 400e18, "tier-2 = 40%");
        // Aggregate virtual depth reached the LQ registry (F2).
        assertEq(reg.beliefOf(ASSET, 1), 600e18, "registry depth tier-1");
        assertEq(reg.beliefOf(ASSET, 2), 400e18, "registry depth tier-2");

        // A second deposit + re-elect tops the election up to the new stake.
        _deposit(ALICE, 1_000e18);
        vault.elect();
        assertEq(tr.lqElected(address(vault), ASSET, false, ASSET, 1), 1_200e18, "topped up");
        assertEq(tr.lqElected(address(vault), ASSET, false, ASSET, 2), 800e18);
    }

    function test_elect_revertsWhenLqRegistryUnwired() public {
        // Fresh transmuter with no LQ registry wired.
        Transmuter t2 = new Transmuter(OWNER, GOV, _defaultConfig(), cdt, paired);
        uint256[] memory tiers = new uint256[](1);
        uint256[] memory weights = new uint256[](1);
        tiers[0] = 1;
        weights[0] = 1e18;
        LqBidderVault v2 = new LqBidderVault(
            LqBidderVault.Params({
                transmuter: address(t2),
                cdt: address(cdt),
                trancheAsset: ASSET,
                junior: false,
                registry: address(0),
                revenueDistributor: REVDIST,
                protocolRateWad: PROTOCOL_RATE,
                name: "x",
                symbol: "x",
                tiers: tiers,
                weights: weights
            })
        );
        vm.expectRevert(LqBidderVault.LqRegistryNotWired.selector);
        v2.elect();
    }

    // ================================================================
    // share-rate appreciation flows to depositor NAV
    // ================================================================

    function test_shareRateAppreciation_flowsToNav() public {
        _deposit(ALICE, 1_000e18);
        uint256 navBefore = vault.totalAssets();

        // Liquidation premium arrives as addRevenue → total_staked rises → the
        // tranche share rate rises → the wrapper's NAV rises AUTOMATICALLY.
        _addRevenue(100e18);

        assertApproxEqAbs(vault.totalAssets(), navBefore + 100e18, 1, "NAV += premium");
        // The share rate rose: ALICE's shares now redeem for more CDT.
        assertGt(vault.convertToAssets(vault.balanceOf(ALICE)), navBefore, "per-share NAV up");
    }

    // ================================================================
    // withdraw exits pro-rata (at appreciated NAV)
    // ================================================================

    function test_withdraw_exitsProRataAtAppreciatedNav() public {
        _deposit(ALICE, 1_000e18);
        vault.elect();
        _addRevenue(100e18); // NAV → ~1100

        uint256 claim = vault.maxWithdraw(ALICE);
        assertApproxEqAbs(claim, 1_100e18, 2, "full claim == appreciated NAV");

        uint256 balBefore = cdt.balanceOf(ALICE);
        vm.prank(ALICE);
        vault.withdraw(550e18, ALICE, ALICE); // withdraw half the value

        assertApproxEqAbs(cdt.balanceOf(ALICE) - balBefore, 550e18, 2, "served in CDT");
        // Tranche position halved; LQ election deflated pro-rata.
        assertApproxEqAbs(vault.totalAssets(), 550e18, 3, "half remains");
        assertLt(tr.lqElected(address(vault), ASSET, false, ASSET, 1), 600e18, "election deflated");
    }

    // ================================================================
    // protocol % paid + recorded on realized gain
    // ================================================================

    function test_settleProtocolPayment_paysAndRecords() public {
        _deposit(ALICE, 1_000e18);
        _addRevenue(100e18); // gain = 100

        uint256 rdBefore = cdt.balanceOf(REVDIST);
        uint256 paid = vault.settleProtocolPayment(); // permissionless

        assertApproxEqAbs(paid, 10e18, 2, "10% of the 100 gain");
        assertApproxEqAbs(cdt.balanceOf(REVDIST) - rdBefore, 10e18, 2, "revdist funded in CDT");
        assertApproxEqAbs(curReg.recorded(address(vault)), 10e18, 2, "payment recorded for ranking");

        // Baseline reset: a second settle with no new gain pays nothing.
        assertEq(vault.settleProtocolPayment(), 0, "no double charge");
    }

    function test_settle_noChargeOnNoGain() public {
        _deposit(ALICE, 1_000e18);
        // No revenue added ⇒ zero gain ⇒ no payment.
        assertEq(vault.settleProtocolPayment(), 0);
        assertEq(curReg.recorded(address(vault)), 0);
    }

    // ================================================================
    // zero discretion
    // ================================================================

    function test_ruleParamsImmutable() public view {
        assertEq(vault.protocolRateWad(), PROTOCOL_RATE);
        assertEq(vault.trancheAsset(), ASSET);
        assertEq(vault.junior(), false);
        assertEq(vault.totalWeight(), 1e18);
        // No owner/guardian/setter exists — the ladder, tranche and rate are
        // fixed for the life of the contract.
    }
}
