// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {DVFixture} from "./DVFixture.sol";
import {DeploymentVaultBase} from "../../contracts/vaults/DeploymentVaultBase.sol";
import {DeploymentVaultFactory} from "../../contracts/vaults/DeploymentVaultFactory.sol";
import {IDeploymentVault} from "../../contracts/interfaces/IDeploymentVault.sol";
import {MockExternalVenue} from "./MockExternalVenue.sol";

/// @dev Mock CDP that accepts repay() and pulls the CDT (mirrors
///      Cdp.repay's pull + clamp-and-refund shape).
contract MockCdpRepay {
    address public cdt;
    uint256 public debt; // clamp target
    bool public frozen;

    struct Call {
        uint256 positionId;
        address owner;
        uint256 amount;
        bytes32 borrowAsset;
    }

    Call[] public calls;

    constructor(address cdt_) {
        cdt = cdt_;
        debt = type(uint256).max;
    }

    function setDebt(uint256 d) external {
        debt = d;
    }

    function setFrozen(bool f) external {
        frozen = f;
    }

    function repay(uint256 positionId, address positionOwner, uint256 amount, bytes32 borrowAsset)
        external
    {
        require(!frozen, "frozen");
        uint256 effective = amount > debt ? debt : amount;
        // Pull only the effective portion (net refund == leaving the excess
        // with the caller, same observable as Cdp's pull-all-refund-excess).
        (bool ok,) = cdt.call(
            abi.encodeWithSignature(
                "transferFrom(address,address,uint256)", msg.sender, address(this), effective
            )
        );
        require(ok, "pull");
        calls.push(Call(positionId, positionOwner, amount, borrowAsset));
    }

    function callCount() external view returns (uint256) {
        return calls.length;
    }
}

/// @notice Yield-intent battery: checkpoint-on-set, principal
///         untouchability, keeper fee, distribute/repay routing,
///         griefing floor, batch try-continue.
contract DeploymentVaultIntentsTest is DVFixture {
    MockCdpRepay internal mockCdp;
    DeploymentVaultBase internal vaultRepay; // CDT vault wired to mockCdp

    function setUp() public override {
        super.setUp();
        mockCdp = new MockCdpRepay(address(cdt));
        // RepayCdp routing needs a real repay() sink: second factory whose
        // cdpContract is the mock, with its own venue instance.
        DeploymentVaultFactory f2 = new DeploymentVaultFactory(
            OWNER,
            GOV,
            address(cdt),
            address(usdc),
            address(transmuter),
            LE,
            address(mockCdp),
            ROUTER
        );
        vm.prank(OWNER);
        f2.registerImplementation(bytes32("erc4626"), address(impl4626));
        MockExternalVenue venue2 = new MockExternalVenue(IERC20(address(cdt)));
        vm.startPrank(CREATOR);
        cdt.approve(address(f2), type(uint256).max);
        vaultRepay = DeploymentVaultBase(
            f2.createVault(
                bytes32("erc4626"), address(cdt), "dvR", "dvR", abi.encode(address(venue2)), 10_000e18
            )
        );
        vm.stopPrank();
        venueRepay = venue2;
    }

    MockExternalVenue internal venueRepay;

    // -----------------------------------------------------------------
    // setIntent
    // -----------------------------------------------------------------

    function test_setIntent_checkpointsCurrentRate() public {
        _deposit(vaultCdt, ALICE, 10_000e18);
        // Yield BEFORE the intent exists.
        vm.prank(OWNER);
        cdt.mint(address(venueCdt), 1_000e18);
        venueCdt.accrueYield(1_000e18);
        vm.prank(ALICE);
        vaultCdt.setIntent(
            IDeploymentVault.IntentMode.Distribute, ALICE, 0, bytes32(0), 100, 0
        );
        // Keeper immediately cranks: nothing to realize — pre-intent yield
        // is checkpointed away.
        address[] memory users = new address[](1);
        users[0] = ALICE;
        uint256 pre = cdt.balanceOf(ALICE);
        vm.prank(KEEPER);
        vaultCdt.fulfillIntents(users);
        assertEq(cdt.balanceOf(ALICE), pre, "pre-intent yield must not be extractable");
        (,,,, uint256 rateCkpt,,) = vaultCdt.intents(ALICE);
        assertEq(rateCkpt, vaultCdt.convertToAssets(1e18));
    }

    function test_setIntent_bounds() public {
        vm.startPrank(ALICE);
        vm.expectRevert(
            abi.encodeWithSelector(DeploymentVaultBase.KeeperFeeTooHigh.selector, 501)
        );
        vaultCdt.setIntent(IDeploymentVault.IntentMode.Distribute, ALICE, 0, bytes32(0), 501, 0);
        vm.expectRevert(DeploymentVaultBase.ZeroAddress.selector);
        vaultCdt.setIntent(
            IDeploymentVault.IntentMode.Distribute, address(0), 0, bytes32(0), 100, 0
        );
        vm.stopPrank();
    }

    // -----------------------------------------------------------------
    // fulfillIntents — Distribute
    // -----------------------------------------------------------------

    function _setupYieldAndIntent(uint256 depositAmt, uint256 yieldAmt, uint16 feeBps)
        internal
    {
        _deposit(vaultCdt, ALICE, depositAmt);
        vm.prank(ALICE);
        vaultCdt.setIntent(
            IDeploymentVault.IntentMode.Distribute, BOB, 0, bytes32(0), feeBps, 0
        );
        vm.prank(OWNER);
        cdt.mint(address(venueCdt), yieldAmt);
        venueCdt.accrueYield(yieldAmt);
    }

    function test_fulfill_distribute_paysYieldMinusKeeperFee() public {
        _setupYieldAndIntent(100_000e18, 10_000e18, 100); // 1% keeper fee
        uint256 preBob = cdt.balanceOf(BOB);
        uint256 preKeeper = cdt.balanceOf(KEEPER);
        uint256 principalPre = vaultCdt.convertToAssets(vaultCdt.balanceOf(ALICE));

        address[] memory users = new address[](1);
        users[0] = ALICE;
        vm.prank(KEEPER);
        vaultCdt.fulfillIntents(users);

        uint256 bobGot = cdt.balanceOf(BOB) - preBob;
        uint256 keeperGot = cdt.balanceOf(KEEPER) - preKeeper;
        assertGt(bobGot, 0, "recipient unpaid");
        assertGt(keeperGot, 0, "keeper unpaid");
        // Fee ≈ 1% of realized yield.
        assertApproxEqRel(keeperGot, (bobGot + keeperGot) / 100, 5e16);
        // PRINCIPAL UNTOUCHED: ALICE's remaining claim ≈ pre-yield deposit.
        uint256 principalPost = vaultCdt.convertToAssets(vaultCdt.balanceOf(ALICE));
        assertApproxEqRel(principalPost, principalPre - (bobGot + keeperGot), 1e15);
        assertGe(principalPost + 1e18, 100_000e18, "principal was consumed");
    }

    function test_fulfill_distribute_productiveKeeperPaidExactlyOnceAndReplayPreservesState()
        public
    {
        address replayKeeper = address(0x4444);
        _setupYieldAndIntent(100_000e18, 10_000e18, 100);
        address[] memory users = new address[](1);
        users[0] = ALICE;

        uint256 principalBefore = vaultCdt.depositPrincipal(ALICE);
        uint256 bobBefore = cdt.balanceOf(BOB);
        uint256 keeperBefore = cdt.balanceOf(KEEPER);
        vm.prank(KEEPER);
        vaultCdt.fulfillIntents(users);

        uint256 recipientPaid = cdt.balanceOf(BOB) - bobBefore;
        uint256 keeperPaid = cdt.balanceOf(KEEPER) - keeperBefore;
        assertGt(recipientPaid, 0, "productive fulfillment must pay the recipient");
        assertGt(keeperPaid, 0, "productive fulfillment must pay its keeper");
        assertEq(vaultCdt.depositPrincipal(ALICE), principalBefore, "yield payout cannot retire principal");

        (,,,, uint256 checkpointAfterFirst,,) = vaultCdt.intents(ALICE);
        uint256 claimAfterFirst = vaultCdt.convertToAssets(vaultCdt.balanceOf(ALICE));
        uint256 replayKeeperBefore = cdt.balanceOf(replayKeeper);
        vm.prank(replayKeeper);
        vaultCdt.fulfillIntents(users);

        (,,,, uint256 checkpointAfterReplay,,) = vaultCdt.intents(ALICE);
        assertEq(cdt.balanceOf(BOB) - bobBefore, recipientPaid, "replay duplicated recipient yield");
        assertEq(cdt.balanceOf(KEEPER) - keeperBefore, keeperPaid, "first keeper credit changed");
        assertEq(cdt.balanceOf(replayKeeper), replayKeeperBefore, "no-op replay paid another keeper");
        assertEq(vaultCdt.depositPrincipal(ALICE), principalBefore, "replay touched principal accounting");
        assertEq(
            vaultCdt.convertToAssets(vaultCdt.balanceOf(ALICE)),
            claimAfterFirst,
            "replay changed the user's retained claim"
        );
        assertEq(checkpointAfterReplay, checkpointAfterFirst, "no-yield replay changed the checkpoint");
    }

    function test_fulfill_minYieldFloor_blocksDustCranks() public {
        _deposit(vaultCdt, ALICE, 100_000e18);
        vm.prank(ALICE);
        vaultCdt.setIntent(
            IDeploymentVault.IntentMode.Distribute, BOB, 0, bytes32(0), 100, 5_000e18
        );
        // Tiny yield below the floor.
        vm.prank(OWNER);
        cdt.mint(address(venueCdt), 100e18);
        venueCdt.accrueYield(100e18);
        address[] memory users = new address[](1);
        users[0] = ALICE;
        uint256 preBob = cdt.balanceOf(BOB);
        vm.prank(KEEPER);
        vaultCdt.fulfillIntents(users);
        assertEq(cdt.balanceOf(BOB), preBob, "dust yield must not be fulfillable");
    }

    function test_fulfill_noIntent_noYield_noop() public {
        _deposit(vaultCdt, ALICE, 1_000e18);
        address[] memory users = new address[](2);
        users[0] = ALICE; // no intent
        users[1] = BOB; // no shares at all
        vm.prank(KEEPER);
        vaultCdt.fulfillIntents(users); // must not revert
    }

    function test_fulfill_batchCap() public {
        address[] memory users = new address[](11);
        vm.prank(KEEPER);
        vm.expectRevert(abi.encodeWithSelector(DeploymentVaultBase.BatchTooLarge.selector, 11));
        vaultCdt.fulfillIntents(users);
    }

    function test_fulfill_onlyYieldEvenIfKeeperFrontRunsLiquidation() public {
        // The liquidation-ordering property: a keeper front-running the LE
        // can move AT MOST the yield the user already owned — the recall
        // still reaches the full principal.
        _setupYieldAndIntent(100_000e18, 10_000e18, 500);
        address[] memory users = new address[](1);
        users[0] = ALICE;
        vm.prank(KEEPER);
        vaultCdt.fulfillIntents(users);
        // LE recalls immediately after: principal is fully reachable.
        vm.prank(LE);
        uint256 sent = vaultCdt.repayUserDebt(ALICE, type(uint128).max);
        assertGe(sent, 99_900e18, "front-run fulfillment ate into principal");
    }

    function test_extFulfillIntent_selfOnly() public {
        vm.prank(ALICE);
        vm.expectRevert(DeploymentVaultBase.OnlySelf.selector);
        vaultCdt.extFulfillIntent(ALICE, ALICE);
    }

    // -----------------------------------------------------------------
    // fulfillIntents — RepayCdp routing
    // -----------------------------------------------------------------

    function test_fulfill_repayCdp_routesYieldToPosition() public {
        _deposit(vaultRepay, ALICE, 100_000e18);
        vm.prank(ALICE);
        vaultRepay.setIntent(
            IDeploymentVault.IntentMode.RepayCdp, address(0), 42, bytes32("CDT"), 100, 0
        );
        vm.prank(OWNER);
        cdt.mint(address(venueRepay), 10_000e18);
        venueRepay.accrueYield(10_000e18);

        address[] memory users = new address[](1);
        users[0] = ALICE;
        vm.prank(KEEPER);
        vaultRepay.fulfillIntents(users);

        assertEq(mockCdp.callCount(), 1, "repay not routed");
        (uint256 pid, address owner_, uint256 amt, bytes32 ba) = mockCdp.calls(0);
        assertEq(pid, 42);
        assertEq(owner_, ALICE);
        assertGt(amt, 0);
        assertEq(ba, bytes32("CDT"));
        assertGt(cdt.balanceOf(address(mockCdp)), 0, "CDT never pulled");
    }

    function test_fulfill_repayCdp_frozenCdpFallsBackToUser() public {
        _deposit(vaultRepay, ALICE, 100_000e18);
        vm.prank(ALICE);
        vaultRepay.setIntent(
            IDeploymentVault.IntentMode.RepayCdp, address(0), 42, bytes32("CDT"), 0, 0
        );
        vm.prank(OWNER);
        cdt.mint(address(venueRepay), 10_000e18);
        venueRepay.accrueYield(10_000e18);
        mockCdp.setFrozen(true);

        address[] memory users = new address[](1);
        users[0] = ALICE;
        uint256 pre = cdt.balanceOf(ALICE);
        vm.prank(KEEPER);
        vaultRepay.fulfillIntents(users);
        // The batch survives; the yield lands with the user directly.
        assertGt(cdt.balanceOf(ALICE), pre, "frozen-CDP yield lost");
        assertEq(mockCdp.callCount(), 0);
    }

    // -----------------------------------------------------------------
    // Reward compounding
    // -----------------------------------------------------------------

    function test_compoundRewards_assetRewardsCreditIdle() public {
        // Default hook claims nothing → no-op, no revert.
        vm.prank(KEEPER);
        vaultCdt.compoundRewards();
    }
}
