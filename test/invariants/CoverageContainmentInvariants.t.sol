// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";

import {CS3Fixture} from "../CS3Fixture.sol";

import {Cdp} from "../../contracts/Cdp.sol";
import {CuratorRegistry} from "../../contracts/CuratorRegistry.sol";
import {CuratorVault} from "../../contracts/vaults/CuratorVault.sol";
import {DeploymentVaultFactory} from "../../contracts/vaults/DeploymentVaultFactory.sol";
import {ICarryCoverage} from "../../contracts/interfaces/ICarryCoverage.sol";
import {MembraneToken} from "../../contracts/lib/Tokenfactory.sol";
import {CdpInternal} from "../../contracts/lib/CdpInternal.sol";

/// @dev The common 4626 surface the handler drives on BOTH venue families
///      (`CuratorVault` and `DeploymentVault4626`) without caring which.
interface IVaultLike {
    function asset() external view returns (address);
    function deposit(uint256 assets, address receiver) external returns (uint256);
    function withdraw(uint256 assets, address receiver, address owner) external returns (uint256);
    function maxWithdraw(address owner) external view returns (uint256);
    function balanceOf(address owner) external view returns (uint256);
}

/// @dev Minimal surface of `CuratorAllocator` (contracts/CuratorAllocator.sol)
///      the handler needs: `CuratorVault._deposit` accepts deposits ONLY from
///      the registry's wired allocator (`DepositMustUseCuratorAllocator`,
///      CuratorVault.sol:671), so every counted CuratorVault deposit must be
///      routed through `allocate`, never called on the vault directly.
interface ICuratorAllocatorMin {
    function allocate(address vault, uint256 amount) external returns (uint256 shares);
}

/// @notice Stateful handler for the CS-3 containment invariants (board item O7,
///         docs/CS3-CONTAINMENT-DESIGN.md §8). Random interleavings of:
///         borrowers opening positions and parking principal in one of four
///         venue kinds; the OWNER toggling the coverage allowlist mid-flight;
///         permissionless listing; venue exits; deregistration; and time hops
///         with accrual.
///
///         The four venues are chosen so every leg of the C2 conjunction is
///         exercised and can independently flip:
///           0. `cvA`   — paired-asset CuratorVault, listed at genesis
///           1. `cvB`   — paired-asset CuratorVault, NOT listed at genesis (the
///                        handler may list it, permissionlessly)
///           2. `cvCdt` — CDT-denominated CuratorVault: listable, but
///                        `redemptionExposed` is FALSE forever (HP-35)
///           3. `dv`    — a bare `DeploymentVault4626`: allowlistable, but
///                        unlistable forever, so ruling C1 holds structurally
///
///         Ghost state: every `(owner, venue, positionId)` triple ever
///         successfully stamped, kept FOREVER — including pairs whose
///         eligibility was later revoked. That set is what invariant 1
///         quantifies over.
contract CS3Handler is Test {
    struct Wiring {
        Cdp cdp;
        DeploymentVaultFactory dvFactory;
        CuratorRegistry registry;
        MembraneToken cdt;
        MembraneToken paired;
        MembraneToken atom;
        address owner;
        address curatorAllocator;
    }

    struct Stamp {
        address owner_;
        address venue;
        uint256 pid;
    }

    Cdp public cdp;
    DeploymentVaultFactory public dvFactory;
    CuratorRegistry public registry;
    MembraneToken public cdt;
    MembraneToken public paired;
    MembraneToken public atom;
    address public owner;
    address public curatorAllocator;

    bytes32 internal constant ATOM_DENOM = bytes32("ATOM");
    uint256 internal constant COLLAT = 2000e18;
    uint256 internal constant DEBT = 100e18;

    address[4] public venues;
    address[3] public users = [address(0x2101), address(0x2102), address(0x2103)];

    mapping(address => uint256) public positionOf;

    Stamp[] internal _stamps;
    mapping(bytes32 => bool) internal _stampSeen;

    // ghosts
    uint256 public gRegisterAttempts;
    uint256 public gRegisterSuccesses;

    constructor(Wiring memory w, address[4] memory venues_) {
        cdp = w.cdp;
        dvFactory = w.dvFactory;
        registry = w.registry;
        cdt = w.cdt;
        paired = w.paired;
        atom = w.atom;
        owner = w.owner;
        curatorAllocator = w.curatorAllocator;
        venues = venues_;
    }

    // ---------------- actions ----------------

    /// @notice Borrow (once per actor), park principal in a venue, then try to
    ///         register it as a coverage venue. The registration is EXPECTED to
    ///         revert for an ineligible venue — that is the hard gate under
    ///         test, and the ghost only records the successes.
    function openAndRegister(uint256 userSeed, uint256 venueSeed, uint256 amount) external {
        address u = users[userSeed % 3];
        address v = venues[venueSeed % 4];
        amount = bound(amount, 1e18, 500e18);

        uint256 pid = _ensurePosition(u);
        if (pid == 0) return;

        address asset_ = IVaultLike(v).asset();
        MembraneToken(asset_).mint(u, amount);
        vm.startPrank(u);
        // `cvA`/`cvB`/`cvCdt` are `CuratorVault`s, which accept deposits ONLY
        // from the wired `CuratorAllocator` (CS-1 cost-basis routing); `dv` is
        // a bare `DeploymentVault4626` with no such gate and takes a direct
        // ERC-4626 deposit. Try the allocator route first (it also legitimately
        // reverts pre-listing, e.g. `cvB` before `listVenue`/`toggleAllowlist`
        // run) and fall back to the direct path for the ungated venue kind.
        MembraneToken(asset_).approve(curatorAllocator, amount);
        try ICuratorAllocatorMin(curatorAllocator).allocate(v, amount) {}
        catch {
            MembraneToken(asset_).approve(v, amount);
            try IVaultLike(v).deposit(amount, u) {}
            catch {
                vm.stopPrank();
                return;
            }
        }
        vm.stopPrank();

        gRegisterAttempts++;
        vm.prank(u);
        try cdp.registerDeploymentVenue(pid, v, amount) {
            gRegisterSuccesses++;
            _record(u, v, pid);
        } catch {}
    }

    function exitVenue(uint256 userSeed, uint256 venueSeed, uint256 amount) external {
        address u = users[userSeed % 3];
        address v = venues[venueSeed % 4];
        uint256 maxW = IVaultLike(v).maxWithdraw(u);
        if (maxW == 0) return;
        amount = bound(amount, 1, maxW);
        vm.prank(u);
        try IVaultLike(v).withdraw(amount, u, u) {} catch {}
    }

    /// @notice The OWNER curation window, exercised mid-flight. Revoking is the
    ///         deliberate RETROACTIVITY of the allowlist (§3): coverage must go
    ///         to zero on the next read with no per-position bookkeeping.
    function toggleAllowlist(uint256 venueSeed, bool on) external {
        address v = venues[venueSeed % 4];
        vm.startPrank(owner);
        if (on) {
            try dvFactory.registerCanonicalCoverageVault(v) {} catch {}
        } else {
            try dvFactory.unregisterCanonicalCoverageVault(v) {} catch {}
        }
        vm.stopPrank();
    }

    /// @notice `CuratorRegistry.list` is PERMISSIONLESS (ruling C2's premise —
    ///         listing proves code identity, never good behaviour), so anyone
    ///         can flip the listing leg for a factory-minted vault.
    function listVenue(uint256 venueSeed) external {
        try registry.list(venues[venueSeed % 4]) {} catch {}
    }

    function deregister(uint256 userSeed, uint256 venueSeed) external {
        address u = users[userSeed % 3];
        uint256 pid = positionOf[u];
        if (pid == 0) return;
        vm.prank(u);
        try cdp.deregisterDeploymentVenue(pid, venues[venueSeed % 4]) {} catch {}
    }

    function hopAndAccrue(uint256 userSeed, uint256 by) external {
        vm.warp(block.timestamp + bound(by, 1 hours, 30 days));
        address u = users[userSeed % 3];
        uint256 pid = positionOf[u];
        if (pid == 0) return;
        uint256[] memory ids = new uint256[](1);
        ids[0] = pid;
        try cdp.accrue(u, ids) {} catch {}
    }

    // ---------------- internals ----------------

    function _ensurePosition(address u) internal returns (uint256 pid) {
        pid = positionOf[u];
        if (pid != 0) return pid;

        atom.mint(u, COLLAT);
        CdpInternal.Fund[] memory f = new CdpInternal.Fund[](1);
        f[0] = CdpInternal.Fund({denom: ATOM_DENOM, amount: COLLAT});
        vm.startPrank(u);
        atom.approve(address(cdp), type(uint256).max);
        try cdp.deposit(0, u, f) returns (uint256 newPid) {
            pid = newPid;
        } catch {
            vm.stopPrank();
            return 0;
        }
        try cdp.increaseDebt(pid, ATOM_DENOM, DEBT) {} catch {}
        vm.stopPrank();
        positionOf[u] = pid;
    }

    function _record(address u, address v, uint256 pid) internal {
        bytes32 k = keccak256(abi.encodePacked(u, v, pid));
        if (_stampSeen[k]) return;
        _stampSeen[k] = true;
        _stamps.push(Stamp({owner_: u, venue: v, pid: pid}));
    }

    // ---------------- views ----------------

    function stampCount() external view returns (uint256) {
        return _stamps.length;
    }

    function stampAt(uint256 i) external view returns (address, address, uint256) {
        Stamp storage s = _stamps[i];
        return (s.owner_, s.venue, s.pid);
    }

    function userAt(uint256 i) external view returns (address) {
        return users[i];
    }

    function venueAt(uint256 i) external view returns (address) {
        return venues[i];
    }
}

/// @notice Board item O7 (docs/CS3-CONTAINMENT-DESIGN.md §8) as executable
///         properties: "no coverage-claimed principal exists outside the
///         `redemptionExposed` set".
///
/// @dev    The eligibility predicate is RECOMPUTED here from the primary organs
///         (`dvFactory.canonicalCoverageVault` ∧ `registry.isListed` ∧
///         `registry.redemptionExposed`) rather than read off
///         `dvFactory.canonicalVenue`. That is deliberate: the invariant must be
///         able to catch the factory's conjunction being implemented as a
///         DISJUNCTION (ruling C6 §8 item 4), which it could not do if it asked
///         the factory for the answer.
contract CoverageContainmentInvariantTest is CS3Fixture {
    CuratorVault internal cvA;
    CuratorVault internal cvB;
    CuratorVault internal cvCdt;
    CS3Handler internal handler;

    function setUp() public override {
        super.setUp();

        cvA = _newCuratorVault(address(pairedTok), bytes32("invA"));
        cvB = _newCuratorVault(address(pairedTok), bytes32("invB"));
        cvCdt = _newCuratorVault(address(cdt), bytes32("invCdt"));

        // Genesis state: cvA listed, cvB not (the handler may list it), cvCdt
        // listed but never redemption-exposed. Every venue — INCLUDING the
        // DeploymentVault — starts owner-allowlisted, so the only thing keeping
        // the DV and cvCdt out is a registry leg. If the conjunction were ever
        // weakened to a disjunction, invariants 3 and 4 would fail immediately.
        registry.list(address(cvA));
        registry.list(address(cvCdt));

        vm.startPrank(OWNER);
        dvFactory.registerCanonicalCoverageVault(address(cvA));
        dvFactory.registerCanonicalCoverageVault(address(cvB));
        dvFactory.registerCanonicalCoverageVault(address(cvCdt));
        dvFactory.registerCanonicalCoverageVault(address(dv));
        cvA.setCdpContract(address(cdp));
        cvB.setCdpContract(address(cdp));
        cvCdt.setCdpContract(address(cdp));
        vm.stopPrank();

        CS3Handler.Wiring memory w = CS3Handler.Wiring({
            cdp: cdp,
            dvFactory: dvFactory,
            registry: registry,
            cdt: cdt,
            paired: pairedTok,
            atom: atomToken,
            owner: OWNER,
            curatorAllocator: address(curatorAllocator)
        });
        address[4] memory vs = [address(cvA), address(cvB), address(cvCdt), address(dv)];
        handler = new CS3Handler(w, vs);

        vm.startPrank(OWNER);
        cdt.grantRole(cdt.MINTER_ROLE(), address(handler));
        pairedTok.grantRole(pairedTok.MINTER_ROLE(), address(handler));
        atomToken.grantRole(atomToken.MINTER_ROLE(), address(handler));
        vm.stopPrank();

        targetContract(address(handler));
    }

    /// @notice ANTI-VACUITY GUARD. Every invariant above is trivially true on a
    ///         handler that never manages to stamp anything, so pin
    ///         deterministically that the harness DOES reach nonzero coverage
    ///         through the eligible venue (index 0 = `cvA`) and DOES fail to
    ///         reach it through the DeploymentVault (index 3). Without this the
    ///         suite could go green by doing nothing.
    function test_handlerReachesRealCoverage_andIsBlockedOnTheDV() public {
        handler.openAndRegister(0, 0, 100e18); // user 0 -> cvA (eligible)
        assertEq(handler.stampCount(), 1, "an eligible registration must land");
        assertEq(handler.gRegisterSuccesses(), 1, "exactly one success so far");

        address u = handler.userAt(0);
        uint256 pid = handler.positionOf(u);
        assertGt(pid, 0, "position opened");
        assertGt(cdp.positionCoverage(pid), 0, "the harness reaches NONZERO coverage");
        assertEq(cdp.positionCoverage(pid), _permittedCoverage(u, pid), "and O7 holds on it");

        handler.openAndRegister(0, 3, 100e18); // user 0 -> dv (ineligible)
        assertEq(handler.gRegisterAttempts(), 2, "the DV registration was attempted");
        assertEq(handler.gRegisterSuccesses(), 1, "...and rejected by STEP 4b");
        assertFalse(_holdsVenue(pid, address(dv)), "no DV pointer entered the position");
    }

    // -----------------------------------------------------------------
    // The C2 conjunction, recomputed from the primary organs.
    // -----------------------------------------------------------------

    function _eligible(address v) internal view returns (bool) {
        return dvFactory.canonicalCoverageVault(v) && registry.isListed(v)
            && registry.redemptionExposed(v);
    }

    /// @dev The coverage a position is ALLOWED to have: the sum of `coverageOf`
    ///      over exactly those registered venues that (a) still hold this
    ///      position's per-owner stamp and (b) satisfy the full conjunction.
    ///      Everything else must contribute zero.
    function _permittedCoverage(address owner_, uint256 pid) internal view returns (uint256 sum) {
        Cdp.DeploymentVenue[] memory list = cdp.getDeployedTo(pid);
        for (uint256 i = 0; i < list.length; i++) {
            address v = list[i].venue;
            if (cdp.venueCoverageClaimedBy(owner_, v) != pid) continue;
            if (!_eligible(v)) continue;
            sum += ICarryCoverage(v).coverageOf(owner_);
        }
    }

    function _eligibleStampedCount(address owner_, uint256 pid) internal view returns (uint256 n) {
        Cdp.DeploymentVenue[] memory list = cdp.getDeployedTo(pid);
        for (uint256 i = 0; i < list.length; i++) {
            address v = list[i].venue;
            if (cdp.venueCoverageClaimedBy(owner_, v) != pid) continue;
            if (_eligible(v)) n++;
        }
    }

    function _holdsVenue(uint256 pid, address venue) internal view returns (bool) {
        Cdp.DeploymentVenue[] memory list = cdp.getDeployedTo(pid);
        for (uint256 i = 0; i < list.length; i++) {
            if (list[i].venue == venue) return true;
        }
        return false;
    }

    // -----------------------------------------------------------------
    // O7
    // -----------------------------------------------------------------

    /// @notice O7 stated literally: no coverage-claimed principal exists outside
    ///         the canonical ∧ listed ∧ `redemptionExposed` set. The coverage the
    ///         Cdp measures must EQUAL the coverage that set can account for, so
    ///         a venue failing any leg contributes nothing — including one whose
    ///         allowlist was revoked mid-flight while it is still stamped and
    ///         still registered.
    function invariant_noCoverageOutsideExposedSet() public view {
        for (uint256 i = 0; i < 3; i++) {
            address u = handler.userAt(i);
            uint256 pid = handler.positionOf(u);
            if (pid == 0) continue;
            assertEq(
                cdp.positionCoverage(pid),
                _permittedCoverage(u, pid),
                "O7: coverage claimed outside the exposed set"
            );
        }
    }

    /// @notice The per-pair form over the FULL ghost set — every `(owner, venue)`
    ///         pair the handler has ever stamped, revoked ones included. A
    ///         position with no currently-eligible stamped venue must read zero.
    function invariant_noCoverageOutsideExposedSet_perStampedPair() public view {
        uint256 n = handler.stampCount();
        for (uint256 i = 0; i < n; i++) {
            (address o, address v, uint256 pid) = handler.stampAt(i);
            if (_eligible(v) && cdp.venueCoverageClaimedBy(o, v) == pid) continue;
            if (_eligibleStampedCount(o, pid) == 0) {
                assertEq(cdp.positionCoverage(pid), 0, "O7: an ineligible venue minted coverage");
            }
        }
    }

    /// @notice HP-38b one layer up: `coverageOf` is capped by the cost basis at
    ///         BOTH layers, so no venue mark can mint coverage.
    function invariant_coverageNeverExceedsPrincipal() public view {
        uint256 n = handler.stampCount();
        for (uint256 i = 0; i < n; i++) {
            (address o, address v,) = handler.stampAt(i);
            assertLe(
                ICarryCoverage(v).coverageOf(o),
                ICarryCoverage(v).depositPrincipal(o),
                "coverageOf exceeds depositPrincipal"
            );
        }
        for (uint256 i = 0; i < 3; i++) {
            address u = handler.userAt(i);
            uint256 pid = handler.positionOf(u);
            if (pid == 0) continue;
            uint256 basis;
            Cdp.DeploymentVenue[] memory list = cdp.getDeployedTo(pid);
            for (uint256 j = 0; j < list.length; j++) {
                basis += ICarryCoverage(list[j].venue).depositPrincipal(u);
            }
            assertLe(cdp.positionCoverage(pid), basis, "position coverage exceeds the total basis");
        }
    }

    /// @notice Ruling C1 as an executable property. The `DeploymentVault` is
    ///         owner-allowlisted in this fixture and still can never cover:
    ///         `CuratorRegistry.list` refuses a non-CuratorVaultFactory
    ///         instance, so the listing and exposure legs are unsatisfiable, and
    ///         STEP 4b therefore never lets a DV pointer into any position.
    function invariant_deploymentVaultNeverCovers() public view {
        // NOTE the allowlist leg is handler-toggleable, so it is NOT asserted
        // here — the point is that the DV is ineligible even when the OWNER has
        // allowlisted it, which the registry legs below guarantee unconditionally.
        assertFalse(registry.isListed(address(dv)), "a DeploymentVault can never be listed");
        assertFalse(_eligible(address(dv)), "C1: a DeploymentVault is never eligible");
        assertFalse(dvFactory.canonicalVenue(address(dv)), "C3: the DV leg is retired");

        for (uint256 i = 0; i < 3; i++) {
            address u = handler.userAt(i);
            uint256 pid = handler.positionOf(u);
            if (pid == 0) continue;
            assertEq(cdp.venueCoverageClaimedBy(u, address(dv)), 0, "a DV took a coverage stamp");
            // Stronger than the pointer check it replaces: whatever the DV
            // itself reports, it contributes nothing to the position.
            assertEq(
                cdp.positionCoverage(pid),
                _permittedCoverage(u, pid),
                "C1: a DeploymentVault minted coverage"
            );
        }
    }

    /// @notice CDT-denominated vaults are excluded by HP-35 forever, even listed
    ///         AND allowlisted — the second structurally unsatisfiable leg.
    function invariant_cdtDenominatedVaultNeverCovers() public view {
        // The allowlist leg is handler-toggleable; the exposure leg is not.
        assertTrue(registry.isListed(address(cvCdt)), "fixture: cvCdt is listed");
        assertFalse(registry.redemptionExposed(address(cvCdt)), "a CDT vault is never exposed");
        assertFalse(_eligible(address(cvCdt)), "a CDT-denominated vault is never eligible");
        assertFalse(dvFactory.canonicalVenue(address(cvCdt)), "and the factory agrees");
    }
}
