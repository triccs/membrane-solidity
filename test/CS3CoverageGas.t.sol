// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {console2} from "forge-std/console2.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {CS3Fixture} from "./CS3Fixture.sol";
import {MockVenue} from "./CuratorVault.t.sol";
import {MockExternalVenue} from "./DeploymentVault/MockExternalVenue.sol";

import {CuratorVault} from "../contracts/vaults/CuratorVault.sol";
import {CuratorBondEscrow} from "../contracts/vaults/CuratorBondEscrow.sol";
import {DeploymentVault4626} from "../contracts/vaults/DeploymentVault4626.sol";

/// @notice F3 GAS HARNESS — the measurement that decided the ruling, kept as
///         the regression pin (2026-09-07).
///
///         WHAT IT DECIDED. The F3 redesign — dropping the `claim` term from
///         `CuratorVault.coverageOf` so it becomes a pure O(1) flow ledger —
///         was originally justified on an UNMEASURED assumption: that a
///         `MAX_QUEUE_LENGTH` (10) `totalAssets()` fan-out cannot fit inside
///         `Cdp.VENUE_VIEW_GAS_LIMIT` (150_000, Cdp.sol:209, applied at
///         Cdp.sol:4167). That assumption was wrong as stated and right in
///         substance, and this harness is what showed the difference.
///
///         Measured cold, through an external staticcall, on the PRE-RULING
///         implementation (`min(_boundedClaim(shares), depositPrincipal)`):
///
///           coverageOf, REAL DeploymentVault4626 venues
///             queue len      1        3         4         5         10
///             cold gas       46,553   111,221   143,555   175,889   337,560
///             completes
///             under 150k?    yes      yes       NO        NO        NO
///
///           coverageOf, cheapest-possible MockVenue venues (a strict floor)
///             queue len      1        3         5         10
///             cold gas       25,918   49,316    72,714    131,210
///             completes?     yes      yes       yes       NO
///
///         The SECOND row of each block is the finding, not the first. The walk
///         was gas-FLOORED, so under a stipend it never out-of-gassed — it
///         `break`s at `VENUE_PROBE_GAS_FLOOR` and fell back to a cached venue
///         total. Past THREE real venues it therefore stopped pricing venues at
///         all while still presenting as an authoritative mark. Demonstrated
///         directly with a real 500e18 venue loss taken AFTER the cache was
///         stamped: through a 150k stipend it read back as the FULL principal,
///         i.e. the degrade hid exactly the loss the mark existed to detect.
///
///         OWNER RULING: ship the flow ledger. The choice was never "strong mark
///         vs weak flow ledger" — it was an honest ledger versus a mark that
///         silently degrades into a cache. Queue length is NOT being capped at 3
///         (a venue skip-list is going in instead), so the mark could not have
///         been rescued by bounding the fan-out.
///
///         WHAT IT PINS NOW. Two live things:
///           - `coverageOf` is CONSTANT in queue length. That is the regression
///             detector against the walk being reintroduced, measured rather
///             than asserted structurally.
///           - `retrievableCdt` still has ONE bounded walk (the liquidity
///             probe), so its cost is still measured here. It is allowed to
///             truncate: nothing persists it, the LE balance-deltas its own
///             side, and `repayUserDebt` STEP 0 re-caps at the true claim
///             before a token moves.
///
/// @dev    MEASUREMENT DISCIPLINE.
///
///         1. The headline number is COLD. `vm.cool` is applied to the vault,
///            every venue, every token and the Transmuter stand-in immediately
///            before the measured call, so the frame pays EIP-2929 cold-account
///            (2,600) and cold-SLOAD (2,100) prices exactly as a real accrual
///            in a fresh transaction does. Warm is reported alongside because
///            the second and third venue reads of a 3-venue position ARE warm
///            for the shared tokens, so the position-level total is not 3x the
///            cold single-vault figure.
///
///         2. The call is an external `staticcall`, not an internal Solidity
///            call, because that is the shape `Cdp` uses
///            (`try ICarryCoverage(v).coverageOf{gas: VENUE_VIEW_GAS_LIMIT}`).
///            The measured figure therefore INCLUDES the CALL overhead the gas
///            cap is applied to. NOTE the 63/64 rule: a `{gas: 150_000}` stipend
///            is capped at 63/64 of what the caller has left, so 150_000 is the
///            ceiling, not a guarantee — a number close to it is already unsafe.
///
///         3. Venue populations, because venue cost is the whole term: plain
///            `MockVenue` ERC-4626 mocks (floor) and REAL `DeploymentVault4626`
///            wrappers (the production shape — their `convertToAssets` cascades
///            into their own external venue view), across both a CDT-denominated
///            and a paired-asset CuratorVault instance.
contract CS3CoverageGasTest is CS3Fixture {
    /// @dev `Cdp.VENUE_VIEW_GAS_LIMIT` (Cdp.sol:209) — the budget under test.
    uint256 internal constant VENUE_VIEW_GAS_LIMIT = 150_000;

    uint256 internal constant CAP_EACH = 1000e18;
    uint256 internal constant DV_STAKE = 500e18;

    /// @dev Accounts to re-cool before every headline measurement.
    address[] internal coolSet;

    // =================================================================
    // Fixture builders
    // =================================================================

    /// @dev Wire `venues` into `v` (caps -> withdrawQueue membership ->
    ///      supplyQueue) and fund `user` so every venue holds a real position.
    function _buildVault(CuratorVault v, address[] memory venues, address user) internal {
        _configureVault(v, venues);
        uint256 need = CAP_EACH * venues.length;
        if (v.asset() == address(cdt)) {
            vm.prank(OWNER);
            cdt.mint(user, need);
        }
        if (v.asset() == address(pairedTok)) _fundRequiredPairedBond(v, need);
        _cvDeposit(v, user, need);
        assertEq(v.withdrawQueueLength(), venues.length, "fixture: queue depth");
    }

    function _buildVaultForPosition(CuratorVault v, address[] memory venues, address user, uint256 positionId)
        internal
    {
        _configureVault(v, venues);
        uint256 need = CAP_EACH * venues.length;
        address asset_ = v.asset();
        if (asset_ == address(cdt)) {
            vm.prank(OWNER);
            cdt.mint(user, need);
        } else {
            _mintPaired(user, need);
        }
        if (asset_ == address(pairedTok)) _fundRequiredPairedBond(v, need);
        vm.startPrank(user);
        IERC20(asset_).approve(address(curatorAllocator), need);
        curatorAllocator.allocate(positionId, address(v), need);
        vm.stopPrank();
        assertEq(v.withdrawQueueLength(), venues.length, "fixture: queue depth");
    }

    function _fundRequiredPairedBond(CuratorVault v, uint256 amount) internal {
        // This fixture's paired token has 18 decimals, so the native deposit
        // amount is canonical AUM; no all-decimal conversion is claimed.
        assertEq(pairedTok.decimals(), 18, "fixture: paired token must use 18 decimals");
        CuratorBondEscrow escrow = CuratorBondEscrow(cvFactory.bondEscrowOf(address(v)));
        uint256 required = escrow.requiredBondForAum(registry.trackedAum(address(v)) + amount);
        uint256 backed = escrow.backedBond();
        if (backed < required) {
            uint256 shortfall = required - backed;
            _mintPaired(CURATOR, shortfall);
            uint256 beforeBalance = pairedTok.balanceOf(address(escrow));
            vm.startPrank(CURATOR);
            pairedTok.approve(address(escrow), shortfall);
            escrow.contribute(shortfall);
            vm.stopPrank();
            assertEq(
                pairedTok.balanceOf(address(escrow)) - beforeBalance, shortfall, "physical paired coverage contribution"
            );
        }
        assertGe(escrow.backedBond(), required, "real paired coverage established");
    }

    function _configureVault(CuratorVault v, address[] memory venues) internal {
        // Allocator-routed funding is admitted only after the factory vault's
        // canonical wiring, curator consent, and owner removal are complete.
        vm.startPrank(OWNER);
        v.setCdpContract(address(cdp));
        v.setCurator(CURATOR);
        vm.stopPrank();
        vm.prank(CURATOR);
        v.acceptCurator();
        vm.prank(OWNER);
        v.renounceOwnership();
        registry.list(address(v));

        vm.startPrank(CURATOR);
        for (uint256 i = 0; i < venues.length; i++) {
            v.submitCap(venues[i], CAP_EACH); // 0 -> CAP_EACH is a RAISE
        }
        vm.stopPrank();
        skip(CV_TIMELOCK);
        for (uint256 i = 0; i < venues.length; i++) {
            v.acceptCap(venues[i]); // permissionless
        }
        vm.prank(CURATOR);
        v.setSupplyQueue(venues);
    }

    function _mockVenues(address asset_, uint256 n) internal returns (address[] memory venues) {
        venues = new address[](n);
        for (uint256 i = 0; i < n; i++) {
            venues[i] = address(new MockVenue(IERC20(asset_)));
            _admitTestVenue(venues[i]);
            coolSet.push(venues[i]);
        }
    }

    /// @dev REAL `DeploymentVault4626` wrappers, one per fresh external venue
    ///      (the factory keys uniqueness on `keccak256(venueData)`).
    function _realDvVenues(uint256 n, uint256 saltBase) internal returns (address[] memory venues) {
        venues = new address[](n);
        vm.prank(OWNER);
        cdt.mint(CREATOR, DV_SEED * n);
        for (uint256 i = 0; i < n; i++) {
            MockExternalVenue ext = new MockExternalVenue(IERC20(address(cdt)));
            coolSet.push(address(ext));
            vm.startPrank(CREATOR);
            cdt.approve(address(dvFactory), DV_SEED);
            venues[i] = dvFactory.createVault(
                IMPL_ID, address(cdt), "gasDv", "gasDv", abi.encode(address(ext), saltBase + i), DV_SEED
            );
            vm.stopPrank();
            coolSet.push(venues[i]);
        }
    }

    // =================================================================
    // Measurement primitives
    // =================================================================

    function _cool(address vault_) internal {
        vm.cool(vault_);
        vm.cool(address(cdt));
        vm.cool(address(pairedTok));
        vm.cool(address(tm));
        vm.cool(address(registry));
        for (uint256 i = 0; i < coolSet.length; i++) {
            vm.cool(coolSet[i]);
        }
    }

    /// @dev Cold external staticcall, measured the way `Cdp` pays for it.
    function _gasCold(address target, bytes memory data) internal returns (uint256 used) {
        _cool(target);
        uint256 g0 = gasleft();
        (bool ok,) = target.staticcall(data);
        used = g0 - gasleft();
        require(ok, "measured view reverted");
    }

    /// @dev Same call, everything already warm (the 2nd/3rd venue of a
    ///      multi-venue position pays closer to this for the shared tokens).
    function _gasWarm(address target, bytes memory data) internal view returns (uint256 used) {
        (bool ok0,) = target.staticcall(data); // warm-up
        require(ok0, "warm-up view reverted");
        uint256 g0 = gasleft();
        (bool ok,) = target.staticcall(data);
        used = g0 - gasleft();
        require(ok, "measured view reverted");
    }

    function _row(string memory label, uint256 n, uint256 cold, uint256 warm) internal pure {
        console2.log(
            string.concat(
                "  ",
                label,
                " n=",
                vm.toString(n),
                "  cold=",
                vm.toString(cold),
                "  warm=",
                vm.toString(warm),
                "  headroom(150k-cold)=",
                cold >= VENUE_VIEW_GAS_LIMIT
                    ? string.concat("-", vm.toString(cold - VENUE_VIEW_GAS_LIMIT))
                    : vm.toString(VENUE_VIEW_GAS_LIMIT - cold)
            )
        );
    }

    // =================================================================
    // GRID 1 — coverageOf is CONSTANT in queue length (the O(1) pin)
    //
    //   Post-ruling `coverageOf` is `depositPrincipal[user]`: one SLOAD, no
    //   venue reads. So its cost must not move between a 1-venue vault and a
    //   full `MAX_QUEUE_LENGTH` one, and it must sit nowhere near the cost of
    //   even a single venue probe (~11,700 cold for the cheapest possible mock,
    //   ~32,300 for a real DeploymentVault). Measured on the REAL
    //   `DeploymentVault4626` population, which is where the old walk was
    //   most expensive and therefore where a regression would show first.
    // =================================================================

    function test_gas_coverageOf_isConstantInQueueLength_realDeploymentVaults() public {
        console2.log("== coverageOf | O(1) pin | REAL DeploymentVault4626 ==");
        uint256[3] memory grid = [uint256(1), 5, 10];
        uint256 first;
        for (uint256 k = 0; k < grid.length; k++) {
            delete coolSet;
            CuratorVault v = _newCuratorVault(address(cdt), bytes32(uint256(0x1000 + k)));
            address[] memory venues = _realDvVenues(grid[k], 0x1000 + k * 100);
            _buildVault(v, venues, ALICE);
            bytes memory call_ = abi.encodeWithSelector(v.coverageOf.selector, ALICE);
            uint256 cold = _gasCold(address(v), call_);
            uint256 warm = _gasWarm(address(v), call_);
            _row("coverageOf/CDT/realDV", grid[k], cold, warm);

            assertEq(v.coverageOf(ALICE), v.depositPrincipal(ALICE), "coverageOf must BE the flow ledger");
            assertLt(cold, 10_000, "coverageOf must cost less than a single venue probe");
            if (k == 0) first = cold;
            // The whole point: 10 venues must cost the same as 1.
            assertEq(cold, first, "coverageOf is not O(1) in queue length any more");
        }
    }

    /// @dev Same pin on the paired-asset instance, so nobody reintroduces a
    ///      Transmuter read on the coverage path either.
    function test_gas_coverageOf_isConstantInQueueLength_pairedInstance() public {
        console2.log("== coverageOf | O(1) pin | paired instance | MockVenue ==");
        uint256[2] memory grid = [uint256(1), 10];
        uint256 first;
        for (uint256 k = 0; k < grid.length; k++) {
            delete coolSet;
            CuratorVault v = _newCuratorVault(address(pairedTok), bytes32(uint256(0x2000 + k)));
            address[] memory venues = _mockVenues(address(pairedTok), grid[k]);
            _buildVault(v, venues, ALICE);
            bytes memory call_ = abi.encodeWithSelector(v.coverageOf.selector, ALICE);
            uint256 cold = _gasCold(address(v), call_);
            _row("coverageOf/paired/mock", grid[k], cold, _gasWarm(address(v), call_));
            assertLt(cold, 10_000, "coverageOf must cost less than a single venue probe");
            if (k == 0) first = cold;
            assertEq(cold, first, "coverageOf is not O(1) in queue length any more");
        }
    }

    // =================================================================
    // GRID 4 — retrievableCdt: ONE bounded walk (liquidity) + Transmuter tail.
    //          The claim walk is GONE — the per-user bound is now
    //          `depositPrincipal`, so this is the only queue walk left on the
    //          LE probe path. Still measured because it still truncates.
    // =================================================================

    function test_gas_retrievableCdt_bothInstances_mockVenues() public {
        console2.log("== retrievableCdt | MockVenue ==");
        uint256[4] memory grid = [uint256(1), 3, 5, 10];
        for (uint256 k = 0; k < grid.length; k++) {
            delete coolSet;
            CuratorVault v = _newCuratorVault(address(cdt), bytes32(uint256(0x4000 + k)));
            address[] memory venues = _mockVenues(address(cdt), grid[k]);
            _buildVault(v, venues, ALICE);
            bytes memory call_ = abi.encodeWithSelector(v.retrievableCdt.selector, ALICE);
            _row("retrievable/CDT/mock", grid[k], _gasCold(address(v), call_), _gasWarm(address(v), call_));
        }
        for (uint256 k = 0; k < grid.length; k++) {
            delete coolSet;
            CuratorVault v = _newCuratorVault(address(pairedTok), bytes32(uint256(0x5000 + k)));
            address[] memory venues = _mockVenues(address(pairedTok), grid[k]);
            _buildVault(v, venues, ALICE);
            bytes memory call_ = abi.encodeWithSelector(v.retrievableCdt.selector, ALICE);
            _row("retrievable/paired/mock", grid[k], _gasCold(address(v), call_), _gasWarm(address(v), call_));
        }
    }

    function test_gas_retrievableCdt_realDeploymentVaults() public {
        console2.log("== retrievableCdt | REAL DeploymentVault4626 ==");
        uint256[4] memory grid = [uint256(1), 3, 5, 10];
        for (uint256 k = 0; k < grid.length; k++) {
            delete coolSet;
            CuratorVault v = _newCuratorVault(address(cdt), bytes32(uint256(0x6000 + k)));
            address[] memory venues = _realDvVenues(grid[k], 0x6000 + k * 100);
            _buildVault(v, venues, ALICE);
            bytes memory call_ = abi.encodeWithSelector(v.retrievableCdt.selector, ALICE);
            _row("retrievable/CDT/realDV", grid[k], _gasCold(address(v), call_), _gasWarm(address(v), call_));
        }
    }

    // =================================================================
    // GRID 5 — the POSITION-level figure: Cdp.positionCoverage over 3
    //          allocator-bound CuratorVaults. The read is three capped
    //          principalOf calls and is independent of each vault's ten
    //          downstream venues.
    // =================================================================

    function test_gas_positionCoverage_threeVenues_tenVenueVaults() public {
        console2.log("== Cdp.positionCoverage | 3 registered CVs x 10 venues each ==");
        delete coolSet;

        uint256 pid = _openPositionWithDebt(ALICE, 1000e18, 100e18);
        for (uint256 j = 0; j < 3; j++) {
            CuratorVault v = _newCuratorVault(address(pairedTok), bytes32(uint256(0x7000 + j)));
            address[] memory venues = _mockVenues(address(pairedTok), 10);
            _buildVaultForPosition(v, venues, ALICE, pid);
            coolSet.push(address(v));
        }
        assertEq(cdp.deployedToLength(pid), 3, "fixture: 3 registered venues");

        bytes memory call_ = abi.encodeWithSelector(cdp.positionCoverage.selector, pid);
        uint256 cold = _gasCold(address(cdp), call_);
        uint256 warm = _gasWarm(address(cdp), call_);
        console2.log(string.concat("  positionCoverage 3x10  cold=", vm.toString(cold), "  warm=", vm.toString(warm)));
        assertGt(cdp.positionCoverage(pid), 0, "the measured read must be a REAL coverage read");
    }
}
