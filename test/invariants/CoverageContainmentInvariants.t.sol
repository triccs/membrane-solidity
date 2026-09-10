// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";

import {Cdp} from "../../contracts/Cdp.sol";
import {Stream4Fixture, S4Allocator} from "../Stream4/Stream4Fixture.t.sol";

/// @notice Stateful driver for allocator-owned binding, principal burns,
///         venue-address failure windows, and post-zero rebinding.
contract CoverageBindingHandler is Test {
    Cdp public immutable cdp;
    S4Allocator public immutable allocator;
    address public immutable engine;
    address public immutable user;
    uint256 public immutable pidA;
    uint256 public immutable pidB;
    address[4] public venues;

    address public lastBannedVenue;
    uint64 public lastBannedAt;
    uint64 public lastBannedUntil;

    constructor(
        Cdp cdp_,
        S4Allocator allocator_,
        address engine_,
        address user_,
        uint256 pidA_,
        uint256 pidB_,
        address[4] memory venues_
    ) {
        cdp = cdp_;
        allocator = allocator_;
        engine = engine_;
        user = user_;
        pidA = pidA_;
        pidB = pidB_;
        venues = venues_;
    }

    function bind(uint256 positionSeed, uint256 venueSeed, uint256 amountSeed) external {
        uint256 pid = positionSeed % 2 == 0 ? pidA : pidB;
        address venue = venues[venueSeed % venues.length];
        uint256 amount = bound(amountSeed, 1, 1_000e18);
        try allocator.bindPrincipal(pid, user, venue, user, amount) {} catch {}
    }

    function burn(uint256 venueSeed, uint256 amountSeed) external {
        address venue = venues[venueSeed % venues.length];
        uint256 pid = cdp.venueCoverageClaimedBy(user, venue);
        if (pid == 0) return;
        uint256 principal = allocator.principalOf(user, venue);
        uint256 burnAmount = bound(amountSeed, 0, principal);
        try allocator.syncPrincipal(pid, user, venue, principal - burnAmount) {} catch {}
    }

    function ban(uint256 venueSeed) external {
        address venue = venues[venueSeed % venues.length];
        uint256 pid = cdp.venueCoverageClaimedBy(user, venue);
        if (pid == 0) return;
        vm.prank(engine);
        cdp.markVenueLiquidationFailed(pid, venue);
        lastBannedVenue = venue;
        lastBannedAt = uint64(block.timestamp);
        lastBannedUntil = cdp.globalVenueBannedUntil(venue);
    }

    function hop(uint256 elapsedSeed) external {
        skip(bound(elapsedSeed, 1, 30 days));
    }
}

contract CoverageContainmentInvariantTest is Stream4Fixture {
    CoverageBindingHandler internal handler;
    uint256 internal pidA;
    uint256 internal pidB;
    address[4] internal venues;

    function setUp() public override {
        super.setUp();
        pidA = _openPositionWithDebt(ALICE, 1000e18, 100e18);
        pidB = _openPositionWithDebt(ALICE, 1000e18, 100e18);
        venues = [address(0xCA01), address(0xCA02), address(0xCA03), address(0xCA04)];
        handler = new CoverageBindingHandler(
            cdp, s4Allocator, address(mEngine), ALICE, pidA, pidB, venues
        );
        targetContract(address(handler));
    }

    function invariant_principalHasExactlyOneBoundPointer() public view {
        uint256 principalSum;
        for (uint256 i = 0; i < venues.length; ++i) {
            address venue = venues[i];
            uint256 principal = s4Allocator.principalOf(ALICE, venue);
            uint256 stamp = cdp.venueCoverageClaimedBy(ALICE, venue);
            if (principal == 0) {
                assertEq(stamp, 0, "zero principal retained a stamp");
                assertFalse(_hasPointer(pidA, venue), "zero principal retained pidA pointer");
                assertFalse(_hasPointer(pidB, venue), "zero principal retained pidB pointer");
                continue;
            }

            assertTrue(stamp == pidA || stamp == pidB, "principal is not position-bound");
            assertTrue(_hasPointer(stamp, venue), "stamped position lacks recall pointer");
            uint256 other = stamp == pidA ? pidB : pidA;
            assertFalse(_hasPointer(other, venue), "principal double-bound across positions");
            assertEq(_pointerAmount(stamp, venue), principal, "pointer diverged from allocator");
            principalSum += principal;
        }
        assertEq(
            cdp.positionCoverage(pidA) + cdp.positionCoverage(pidB),
            principalSum,
            "coverage does not conserve measured principal"
        );
    }

    function invariant_pointerListsRemainBounded() public view {
        assertLe(cdp.deployedToLength(pidA), cdp.MAX_DEPLOYMENT_VENUES_PER_POSITION());
        assertLe(cdp.deployedToLength(pidB), cdp.MAX_DEPLOYMENT_VENUES_PER_POSITION());
    }

    function invariant_failureBanIsVenueScopedAndTwelveHours() public view {
        address venue = handler.lastBannedVenue();
        if (venue == address(0)) return;
        assertEq(cdp.globalVenueBannedUntil(venue), handler.lastBannedUntil());
        assertEq(handler.lastBannedUntil(), handler.lastBannedAt() + 12 hours);
        if (s4Allocator.principalOf(ALICE, venue) == 0) return;
        uint256 stamp = cdp.venueCoverageClaimedBy(ALICE, venue);
        assertTrue(stamp == pidA || stamp == pidB, "temporary ban released binding");
        assertTrue(_hasPointer(stamp, venue), "temporary ban removed recall pointer");
    }

    function _hasPointer(uint256 pid, address venue) internal view returns (bool) {
        Cdp.DeploymentVenue[] memory list = cdp.getDeployedTo(pid);
        for (uint256 i = 0; i < list.length; ++i) {
            if (list[i].venue == venue) return true;
        }
        return false;
    }

    function _pointerAmount(uint256 pid, address venue) internal view returns (uint256) {
        Cdp.DeploymentVenue[] memory list = cdp.getDeployedTo(pid);
        for (uint256 i = 0; i < list.length; ++i) {
            if (list[i].venue == venue) return list[i].deployedAmount;
        }
        return 0;
    }
}
