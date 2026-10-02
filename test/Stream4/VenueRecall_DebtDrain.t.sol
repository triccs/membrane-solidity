// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Stream4Fixture, HonestVenue} from "./Stream4Fixture.t.sol";
import {Cdp} from "../../contracts/Cdp.sol";

/// @notice REMEDIATION (Stream 4 / DV-3, DV-7): `applyVenueRecall` is the
///         engine-only entrypoint that reduces position debt via balance-
///         delta. These tests pin its LIFO drain semantics + the venue-
///         side informational bookkeeping.
contract VenueRecall_DebtDrainTest is Stream4Fixture {
    HonestVenue internal venue;
    uint256 internal pid;

    function setUp() public override {
        super.setUp();
        venue = new HonestVenue(cdt);
        venue.fund(ALICE, 100e18);
        pid = _openPositionWithDebt(ALICE, 1000e18, 500e18);

        _bindVenue(pid, ALICE, address(venue), 100e18);
    }

    function test_ApplyRecall_ReducesDebt() public {
        uint256 debtBefore = cdp.positionDebt(pid);
        assertEq(debtBefore, 500e18);

        _fundRecallBurn(200e18);
        vm.prank(address(mEngine));
        cdp.applyVenueRecall(pid, address(venue), 200e18);

        uint256 debtAfter = cdp.positionDebt(pid);
        assertEq(debtAfter, 300e18, "debt reduced by recall");
    }

    function test_ApplyRecall_CapsAtCurrentDebt() public {
        // Asking to apply more than current debt clamps at debt.
        _fundRecallBurn(500e18);
        vm.prank(address(mEngine));
        cdp.applyVenueRecall(pid, address(venue), 999e18);
        assertEq(cdp.positionDebt(pid), 0);
    }

    function test_ApplyRecall_UpdatesVenueInformationalAmount() public {
        // Production CuratorVault recalls burn shares and synchronize the
        // allocator ledger before Cdp applies the received CDT to debt.
        s4Allocator.setPrincipal(ALICE, address(venue), 50e18);
        s4Allocator.sync(pid, ALICE, address(venue));
        _fundRecallBurn(50e18);
        vm.prank(address(mEngine));
        cdp.applyVenueRecall(pid, address(venue), 50e18);

        Cdp.DeploymentVenue[] memory list = cdp.getDeployedTo(pid);
        assertEq(list[0].deployedAmount, 50e18, "deployedAmount decremented by recall");
    }

    function test_ApplyRecall_DecrementsCreditMinted() public {
        uint256 mintedBefore = cdp.creditMinted();
        _fundRecallBurn(200e18);
        vm.prank(address(mEngine));
        cdp.applyVenueRecall(pid, address(venue), 200e18);
        assertEq(cdp.creditMinted(), mintedBefore - 200e18, "creditMinted ledger updated");
    }

    function test_ApplyRecall_DecrementsTotalBorrowedAgainstAsset() public {
        uint256 borrowBefore = cdp.totalBorrowedAgainstAsset(ATOM);
        _fundRecallBurn(150e18);
        vm.prank(address(mEngine));
        cdp.applyVenueRecall(pid, address(venue), 150e18);
        assertEq(cdp.totalBorrowedAgainstAsset(ATOM), borrowBefore - 150e18);
    }

    function test_ApplyRecall_ZeroAmountIsNoop() public {
        uint256 debtBefore = cdp.positionDebt(pid);
        vm.prank(address(mEngine));
        cdp.applyVenueRecall(pid, address(venue), 0);
        assertEq(cdp.positionDebt(pid), debtBefore);
    }

    function test_MarkFailed_RetainsPointerAndAppliesTwelveHourBan() public {
        // Bind a second venue to prove the failure is venue-address scoped and
        // does not rewrite either bounded recall pointer.
        HonestVenue v2 = new HonestVenue(cdt);
        v2.fund(ALICE, 100e18);
        _bindVenue(pid, ALICE, address(v2), 100e18);

        assertEq(cdp.deployedToLength(pid), 2);

        vm.prank(address(mEngine));
        cdp.markVenueLiquidationFailed(pid, address(venue));

        assertEq(cdp.deployedToLength(pid), 2, "temporary ban removed a recall pointer");
        Cdp.DeploymentVenue[] memory list = cdp.getDeployedTo(pid);
        assertEq(list[0].venue, address(venue));
        assertEq(list[1].venue, address(v2));
        assertEq(cdp.venueCoverageClaimedBy(ALICE, address(venue)), pid, "coverage stamp cleared");
        assertEq(cdp.globalVenueBannedUntil(address(venue)), uint64(block.timestamp + 12 hours));
    }

    function _fundRecallBurn(uint256 amount) internal {
        vm.prank(OWNER);
        cdt.mint(address(cdp), amount);
    }
}
