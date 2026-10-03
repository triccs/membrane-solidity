// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {PointsSystemV2} from "../contracts/PointsSystemV2.sol";
import {PointsSystem, IVolWindowSource} from "../contracts/PointsSystem.sol";
import {CuratorVestingLedger} from "../contracts/CuratorVestingLedger.sol";
import {MembraneToken} from "../contracts/lib/Tokenfactory.sol";

contract V2MockTracker is IVolWindowSource {
    bool public flag;

    function setVolatile(bool v) external {
        flag = v;
    }

    function anyVolatile(bytes32[] calldata) external view returns (bool) {
        return flag;
    }

    function observeMany(bytes32[] calldata) external pure returns (uint256) {
        return 0;
    }
}

contract V2MockRegistry {
    mapping(address => bool) public isListed;

    function setListed(address v, bool b) external {
        isListed[v] = b;
    }
}

/// @notice PointsSystemV2: R1/R9/R11 bucket routing, tenure, vesting-ledger
///         claims, loss burn. Value assertions are MBRN balance / ledger
///         deltas, not events (validation §7.3).
contract PointsSystemV2Test is Test {
    MembraneToken mbrn;
    PointsSystemV2 ps;
    CuratorVestingLedger ledger;
    V2MockTracker tracker;
    V2MockRegistry registry;

    address cdp = address(0xC0);
    address disco = address(0xD15C0);
    address transmuter = address(0x7A);
    address vault = address(0x7A017);
    address alice = address(0xA11CE);
    address bob = address(0xB0B);
    address aff = address(0xAFF);

    uint256 constant EPOCH = 30 days;
    uint256 constant YEAR = 365 days;

    function setUp() public {
        vm.warp(1_000_000);
        mbrn = new MembraneToken("MBRN", "MBRN", address(this));
        tracker = new V2MockTracker();
        registry = new V2MockRegistry();
        registry.setListed(vault, true);
        ledger = new CuratorVestingLedger(IERC20(address(mbrn)));
        ps = new PointsSystemV2(IERC20(address(mbrn)));
        address[] memory slashers = new address[](1);
        slashers[0] = address(ps);
        ledger.initialize(address(ps), slashers);
        ps.initialize(cdp, disco, transmuter, address(tracker), address(registry), address(ledger));
        mbrn.grantRole(mbrn.MINTER_ROLE(), address(ps));
        mbrn.grantRole(mbrn.MINTER_ROLE(), address(ledger));
    }

    function _disco(address who, uint256 v) internal {
        vm.prank(disco);
        ps.awardLenderRevenue(who, v);
    }

    function _claim(uint256 e, PointsSystemV2.Bucket b, address who) internal returns (uint256 got) {
        uint256 before = mbrn.balanceOf(who);
        vm.prank(who);
        ps.claim(e, b, who);
        got = mbrn.balanceOf(who) - before;
    }

    // -----------------------------------------------------------------
    // Routing (R1 / R9)
    // -----------------------------------------------------------------

    function test_discoRevenue_isCuratorWeight_withStartTenure() public {
        _disco(alice, 100e18);
        assertEq(ps.userWeight(0, PointsSystemV2.Bucket.CuratorLiquid, alice), 100e18);
        assertEq(ps.userWeight(0, PointsSystemV2.Bucket.CuratorVested, alice), 120e18); // w = 1.2
        assertEq(ps.userWeight(0, PointsSystemV2.Bucket.LenderRevenue, alice), 0);
    }

    function test_transmuterRevenue_isLenderRevenue() public {
        vm.prank(transmuter);
        ps.awardLenderRevenue(bob, 50e18);
        assertEq(ps.userWeight(0, PointsSystemV2.Bucket.LenderRevenue, bob), 50e18);
        assertEq(ps.userWeight(0, PointsSystemV2.Bucket.CuratorLiquid, bob), 0);
    }

    function test_affiliateRouting() public {
        vm.prank(disco);
        ps.awardAffiliateFee(aff, 10e18, PointsSystem.Class.Lender);
        vm.prank(transmuter);
        ps.awardAffiliateFee(aff, 20e18, PointsSystem.Class.Lender);
        vm.prank(cdp);
        ps.awardAffiliateFee(aff, 30e18, PointsSystem.Class.Borrower);
        vm.prank(vault);
        ps.awardAffiliateFee(aff, 40e18, PointsSystem.Class.RiskManager);
        assertEq(ps.userWeight(0, PointsSystemV2.Bucket.CuratorLiquid, aff), 50e18);
        assertEq(ps.userWeight(0, PointsSystemV2.Bucket.LenderRevenue, aff), 20e18);
        assertEq(ps.userWeight(0, PointsSystemV2.Bucket.Borrower, aff), 30e18);
        assertEq(ps.userWeight(0, PointsSystemV2.Bucket.CuratorVested, aff), 0, "affiliates never vest");
    }

    function test_auth() public {
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(PointsSystemV2.NotLtvDisco.selector, alice));
        ps.awardLenderRevenue(alice, 1);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(PointsSystemV2.NotListedVault.selector, alice));
        ps.awardCuratorFee(alice, 1, 1e18, 0);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(PointsSystemV2.NotListedVault.selector, alice));
        ps.reportCuratorLoss(alice, 1e17);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(PointsSystemV2.NotCdp.selector, alice));
        ps.onDebtAction(1, alice, 1, new bytes32[](0));
    }

    // -----------------------------------------------------------------
    // Sacrifice keys on the PAYER's class (LtvDisco reads Lender)
    // -----------------------------------------------------------------

    function test_sacrifice_usesPayerClass() public {
        vm.prank(alice);
        ps.setSacrifice(PointsSystem.Class.Lender, 1e18); // 2x
        _disco(alice, 100e18);
        assertEq(ps.userWeight(0, PointsSystemV2.Bucket.CuratorLiquid, alice), 200e18);
        assertEq(ps.userWeight(0, PointsSystemV2.Bucket.CuratorVested, alice), 240e18);
    }

    // -----------------------------------------------------------------
    // Vault curators: skin floor + multiplier (R11), no L3
    // -----------------------------------------------------------------

    function test_vaultCurator_skinFloorAndMultiplier() public {
        vm.prank(vault);
        ps.awardCuratorFee(alice, 100e18, 0.5e16, 0); // below 1% floor
        assertEq(ps.userWeight(0, PointsSystemV2.Bucket.CuratorLiquid, alice), 0);
        vm.prank(vault);
        ps.awardCuratorFee(alice, 100e18, 1e17, 5e17); // saturated skin, gain ignored
        assertEq(ps.userWeight(0, PointsSystemV2.Bucket.CuratorLiquid, alice), 200e18);
        assertEq(ps.userWeight(0, PointsSystemV2.Bucket.CuratorVested, alice), 240e18);
    }

    // -----------------------------------------------------------------
    // Claims: liquid mint vs vested tranche; budget is the cap
    // -----------------------------------------------------------------

    function test_claims_liquidMints_vestedOpensTranche() public {
        _disco(alice, 100e18);
        _disco(bob, 300e18);
        vm.warp(block.timestamp + EPOCH);

        assertEq(_claim(0, PointsSystemV2.Bucket.CuratorLiquid, alice), 25_000e18);
        assertEq(_claim(0, PointsSystemV2.Bucket.CuratorLiquid, bob), 75_000e18);

        // Vested: no MBRN minted, a 4-year tranche instead. Permissionless.
        uint256 supplyBefore = mbrn.totalSupply();
        vm.prank(bob);
        ps.claim(0, PointsSystemV2.Bucket.CuratorVested, alice);
        assertEq(mbrn.totalSupply(), supplyBefore, "vested claim must not mint");
        assertEq(ledger.unvested(alice), 50_000e18);

        vm.warp(block.timestamp + 4 * YEAR);
        uint256 b0 = mbrn.balanceOf(alice);
        vm.prank(alice);
        ledger.release();
        assertEq(mbrn.balanceOf(alice) - b0, 50_000e18);
    }

    function test_claim_liquidOnlyBySelf_and_openEpochReverts() public {
        _disco(alice, 1e18);
        vm.expectRevert(abi.encodeWithSelector(PointsSystemV2.EpochStillOpen.selector, 0));
        vm.prank(alice);
        ps.claim(0, PointsSystemV2.Bucket.CuratorLiquid, alice);
        vm.warp(block.timestamp + EPOCH);
        vm.expectRevert(abi.encodeWithSelector(PointsSystemV2.NotClaimant.selector, bob, alice));
        vm.prank(bob);
        ps.claim(0, PointsSystemV2.Bucket.CuratorLiquid, alice);
    }

    /// @dev Two-sided bound (N10). Claimants want MORE than their pro-rata
    ///      share; the attacker direction is total minted > budget. Floor
    ///      rounding may leave ≤ 1 wei per claimant unminted (never more).
    function testFuzz_bucketMintBounded(uint96 a, uint96 b, uint96 c) public {
        // ≥ 1e18 each so every claimant's share is nonzero (a dust holder's
        // zero share reverts NothingToClaim by design, as in v1).
        a = uint96(bound(a, 1e18, 1e30));
        b = uint96(bound(b, 1e18, 1e30));
        c = uint96(bound(c, 1e18, 1e30));
        vm.prank(transmuter);
        ps.awardLenderRevenue(alice, a);
        vm.prank(transmuter);
        ps.awardLenderRevenue(bob, b);
        vm.prank(transmuter);
        ps.awardLenderRevenue(aff, c);
        vm.warp(block.timestamp + EPOCH);
        uint256 total = _claim(0, PointsSystemV2.Bucket.LenderRevenue, alice)
            + _claim(0, PointsSystemV2.Bucket.LenderRevenue, bob)
            + _claim(0, PointsSystemV2.Bucket.LenderRevenue, aff);
        assertLe(total, ps.BUDGET_LENDER_REVENUE(), "minted above bucket");
        assertGe(total + 3, ps.BUDGET_LENDER_REVENUE(), "under-minted beyond rounding");
    }

    // -----------------------------------------------------------------
    // Tenure
    // -----------------------------------------------------------------

    /// @dev Time is tracked in a local: under via-IR, repeated
    ///      `block.timestamp + x` reads inside one test can be cached across
    ///      `vm.warp` calls.
    function test_tenure_rampsWithContinuousActivity() public {
        uint256 t = block.timestamp;
        for (uint256 i; i < 13; ++i) {
            _disco(alice, 1e18);
            t += EPOCH;
            vm.warp(t);
        }
        // 13 epochs = 390 days ≥ 1 year ⇒ year-2 weight.
        uint256 e = ps.currentEpoch();
        _disco(alice, 100e18);
        assertEq(ps.userWeight(e, PointsSystemV2.Bucket.CuratorVested, alice), 100e18 * (1.2e18 + uint256(0.8e18) / 3) / 1e18);
    }

    function test_tenure_resetsAfterGap() public {
        uint256 t = block.timestamp;
        for (uint256 i; i < 13; ++i) {
            _disco(alice, 1e18);
            t += EPOCH;
            vm.warp(t);
        }
        assertGt(ps.tenureWeight(alice), 1.2e18);
        t += 4 * EPOCH; // > 3 idle epochs
        vm.warp(t);
        assertEq(ps.tenureWeight(alice), 1.2e18);
        uint256 e = ps.currentEpoch();
        _disco(alice, 100e18);
        assertEq(ps.userWeight(e, PointsSystemV2.Bucket.CuratorVested, alice), 120e18);
    }

    // -----------------------------------------------------------------
    // Loss burn (R10/R11)
    // -----------------------------------------------------------------

    function test_realizedLoss_burnsUnvestedByRatio() public {
        _disco(alice, 100e18);
        vm.warp(block.timestamp + EPOCH);
        ps.claim(0, PointsSystemV2.Bucket.CuratorVested, alice);
        uint256 u = ledger.unvested(alice);
        vm.prank(vault);
        ps.reportCuratorLoss(alice, 0.25e18);
        assertEq(ledger.unvested(alice), u - u / 4);
        // Liquid claim untouched by the burn.
        assertEq(_claim(0, PointsSystemV2.Bucket.CuratorLiquid, alice), 100_000e18);
    }

    // -----------------------------------------------------------------
    // Borrower bucket (v1 machine)
    // -----------------------------------------------------------------

    function test_borrowerWindow_retiredDebtWeights() public {
        bytes32[] memory d = new bytes32[](1);
        tracker.setVolatile(true);
        vm.prank(cdp);
        ps.onDebtAction(7, bob, 1_000e18, d);
        tracker.setVolatile(false);
        vm.prank(cdp);
        ps.onDebtAction(7, bob, 600e18, d);
        assertEq(ps.userWeight(0, PointsSystemV2.Bucket.Borrower, bob), 400e18);
        vm.warp(1_000_000 + EPOCH);
        // Sole borrower takes the whole (R13) 5K bucket.
        assertEq(_claim(0, PointsSystemV2.Bucket.Borrower, bob), 5_000e18);
    }
}
