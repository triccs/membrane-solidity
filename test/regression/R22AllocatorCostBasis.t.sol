// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {CuratorRegistry} from "../../contracts/CuratorRegistry.sol";
import {CuratorAllocator} from "../../contracts/CuratorAllocator.sol";
import {CuratorVault} from "../../contracts/vaults/CuratorVault.sol";
import {CuratorVaultFactory} from "../../contracts/CuratorVaultFactory.sol";
import {RedemptionEngine} from "../../contracts/RedemptionEngine.sol";
import {Mintable, DrawSeam, RevDistSink} from "../RedemptionEngineIntegration.t.sol";
import {MarkableVenue} from "./R15TrackedAum.t.sol";
import {
    AllowAllCuratorVaultAdmission,
    AllowAllDeploymentVaultProvenance,
    deployCuratorVaultFactory
} from "../mocks/MockDeploymentVaultProvenance.sol";

/// @title  R22 — allocator and vault cost bases must retire together
/// @notice REGRESSION + CLASS DETECTOR for the allocator's lossy-burn defect.
///
///         THE DEFECT. CuratorVault retires `depositPrincipal` by the fraction
///         of shares burned, rounded toward the charge side. CuratorAllocator
///         used `min(actualValue, shareProRataPrincipal)` instead. A lossy full
///         exit therefore burned every share and zeroed the vault-local basis,
///         while leaving the realized loss stranded in allocator principal and
///         registry tracked AUM with no owner and no remaining claim.
///
///         THE RULE. Realized assets describe the exit outcome. Cost basis is
///         attached to shares and must retire solely with those shares. The
///         deterministic full-loss regression proves the instance; the focused
///         fuzz and sequence fuzz enforce the whole proportional-debit class.
contract R22AllocatorCostBasisTest is Test {
    CuratorRegistry internal registry;
    CuratorAllocator internal allocator;
    RedemptionEngine internal engine;
    CuratorVaultFactory internal factory;
    CuratorVault internal vault;

    Mintable internal cdt;
    Mintable internal usdc;
    MarkableVenue internal venue;
    DrawSeam internal draw;
    RevDistSink internal revdist;

    address internal constant OWNER = address(0xA11CE);
    address internal constant GOV = address(0xB0B);
    address internal constant CURATOR = address(0xC0FFEE);
    address internal constant VAULT_ALLOCATOR = address(0xA110C);
    address internal constant ATTACKER = address(0xBAD);
    address internal constant HONEST = address(0x600D);

    uint256 internal constant TL = 1 days;
    uint256 internal constant PRINCIPAL = 1_000_000e18;
    uint256 internal constant BOND = 2_000_000e18;

    function setUp() public {
        vm.warp(30 days);
        cdt = new Mintable("CDT");
        usdc = new Mintable("USDC");
        revdist = new RevDistSink();
        draw = new DrawSeam(cdt, usdc);

        factory = deployCuratorVaultFactory(address(new AllowAllDeploymentVaultProvenance()));
        registry = new CuratorRegistry(OWNER, GOV, IERC20(address(cdt)));
        engine = new RedemptionEngine(address(registry), address(cdt), address(usdc), address(usdc));
        allocator = new CuratorAllocator(registry, address(cdt), address(usdc));
        vm.startPrank(OWNER);
        registry.initialize(
            address(revdist), address(new AllowAllCuratorVaultAdmission()), address(engine), address(allocator)
        );
        registry.setTransmuter(address(draw));
        registry.setServedAssetDenom(bytes32("USDC"));
        vm.stopPrank();

        CuratorVault.CoreParams memory p = CuratorVault.CoreParams({
            owner: OWNER,
            asset: address(usdc),
            name: "cvUSDC",
            symbol: "cvUSDC",
            cdt: address(cdt),
            registry: address(registry),
            drawTracker: address(draw),
            revenueDistributor: address(revdist),
            timelock: TL,
            bufferTargetWad: 0
        });
        vault = CuratorVault(factory.createCuratorVault(p, bytes32("r22")));

        venue = new MarkableVenue(IERC20(address(usdc)));
        vm.startPrank(OWNER);
        vault.setCurator(CURATOR);
        vault.setIsAllocator(VAULT_ALLOCATOR, true);
        vm.stopPrank();
        vm.prank(CURATOR);
        vault.acceptCurator();
        vm.prank(CURATOR);
        vault.submitCap(address(venue), 100_000_000e18);
        vm.warp(block.timestamp + TL);
        vault.acceptCap(address(venue));
        address[] memory q = new address[](1);
        q[0] = address(venue);
        vm.prank(VAULT_ALLOCATOR);
        vault.setSupplyQueue(q);

        registry.list(address(vault));

        cdt.mint(address(this), BOND);
        cdt.approve(address(registry), BOND);
        registry.postBond(address(vault), BOND);

        usdc.mint(ATTACKER, 10_000_000e18);
        usdc.mint(HONEST, 10_000_000e18);
    }

    function _allocate(address who, uint256 amount) internal returns (uint256 shares) {
        vm.startPrank(who);
        usdc.approve(address(allocator), amount);
        shares = allocator.allocate(address(vault), amount);
        vm.stopPrank();
    }

    function _unwind(address who, uint256 shares) internal returns (uint256 assets) {
        vm.prank(who);
        assets = allocator.unwind(address(vault), shares);
    }

    // =================================================================
    // Probe liveness — the attack machinery must actually move numbers
    // =================================================================

    /// @notice Guards against a vacuous pass. If marking the venue down did not
    ///         change how many shares an allocation buys, every test below would
    ///         pass for the wrong reason.
    function test_R22_ProbeIsLive() public {
        _allocate(ATTACKER, PRINCIPAL);
        uint256 sharesAtPar = vault.previewDeposit(1000e18);

        venue.markDown((venue.totalAssets() * 99) / 100);
        uint256 sharesAfterMarkdown = vault.previewDeposit(1000e18);

        assertGt(
            sharesAfterMarkdown,
            sharesAtPar * 10,
            "PROBE DEAD: a 99% venue markdown did not materially change share price"
        );
    }

    /// @notice INSTANCE REGRESSION: realized venue loss changes the assets paid
    ///         for a share burn, but cannot leave principal attached to shares
    ///         that no longer exist. A full exit retires both books exactly.
    function test_R22_LossyFullExitZerosAllocatorPrincipalAndTrackedAum() public {
        uint256 shares = _allocate(ATTACKER, PRINCIPAL);
        venue.markDown(venue.totalAssets() / 2);

        uint256 assetsOut = _unwind(ATTACKER, shares);

        assertLt(assetsOut, PRINCIPAL, "precondition: exit must realize a loss");
        assertEq(vault.balanceOf(ATTACKER), 0, "vault shares not fully burned");
        assertEq(allocator.shareOf(ATTACKER, address(vault)), 0, "allocator shares not fully burned");
        assertEq(allocator.principalOf(ATTACKER, address(vault)), 0, "principal survived a full burn");
        assertEq(vault.depositPrincipal(ATTACKER), 0, "vault-local principal survived a full burn");
        assertEq(registry.trackedAum(address(vault)), 0, "tracked AUM survived a full burn");
        assertEq(registry.trackedOutflow(address(vault)), PRINCIPAL, "full principal was not retired");
    }

    /// @notice CLASS DETECTOR: every lossy partial burn consumes the same
    ///         share-pro-rata cost basis in both the allocator and CuratorVault.
    ///         `actualValue` is outcome telemetry, never the debit denominator.
    function testFuzz_R22_LossyBurnDebitsPureShareProRata(uint16 lossBpsSeed, uint16 burnBpsSeed) public {
        uint256 shares = _allocate(ATTACKER, PRINCIPAL);
        uint256 lossBps = bound(uint256(lossBpsSeed), 1000, 9000);
        venue.markDown(Math.mulDiv(venue.totalAssets(), lossBps, 10_000));

        uint256 burnBps = bound(uint256(burnBpsSeed), 1000, 9000);
        uint256 sharesToBurn = Math.mulDiv(shares, burnBps, 10_000);
        uint256 principalBefore = allocator.principalOf(ATTACKER, address(vault));
        uint256 expectedDebit = Math.mulDiv(principalBefore, sharesToBurn, shares, Math.Rounding.Ceil);

        uint256 assetsOut = _unwind(ATTACKER, sharesToBurn);

        assertLt(assetsOut, expectedDebit, "precondition: burn must realize a loss");
        assertEq(
            allocator.principalOf(ATTACKER, address(vault)),
            principalBefore - expectedDebit,
            "allocator debit depends on realized assets instead of burned shares"
        );
        assertEq(
            vault.depositPrincipal(ATTACKER),
            principalBefore - expectedDebit,
            "allocator and vault-local cost bases diverged"
        );
        assertEq(
            registry.trackedAum(address(vault)),
            principalBefore - expectedDebit,
            "registry and allocator cost bases diverged"
        );
    }

    // =================================================================
    // Cost-basis alignment under mark changes
    // =================================================================

    /// @notice Repeated markdown/allocation/exit cycles cannot split the three
    ///         cost-basis books. Each burn applies the same ceil-rounded share
    ///         fraction even though the assets returned are below that debit.
    function test_R22_MarkdownCannotDecoupleCostBasisBooks() public {
        _allocate(ATTACKER, PRINCIPAL);
        assertEq(registry.trackedAum(address(vault)), PRINCIPAL, "precondition: 1M routed");

        for (uint256 i = 0; i < 12; i++) {
            uint256 book = venue.totalAssets();
            if (book > 1) venue.markDown((book * 99) / 100);

            uint256 dust = 1000e18;
            if (registry.trackedAum(address(vault)) + dust > registry.aumCap(address(vault))) break;
            uint256 got = _allocate(ATTACKER, dust);
            if (got == 0) break;
            uint256 held = allocator.shareOf(ATTACKER, address(vault));
            uint256 principal = allocator.principalOf(ATTACKER, address(vault));
            uint256 expectedDebit = Math.mulDiv(principal, got, held, Math.Rounding.Ceil);
            uint256 assetsOut = _unwind(ATTACKER, got);
            assertLt(assetsOut, expectedDebit, "precondition: cycle did not realize a loss");
            uint256 expectedRemaining = principal - expectedDebit;
            assertEq(
                allocator.principalOf(ATTACKER, address(vault)),
                expectedRemaining,
                "R22: allocator did not debit share-pro-rata principal"
            );
            assertEq(vault.depositPrincipal(ATTACKER), expectedRemaining, "R22: vault basis diverged");
            assertEq(registry.trackedAum(address(vault)), expectedRemaining, "R22: registry basis diverged");
        }
    }

    /// @notice PROPERTY UNDER ATTACK: one minter's activity must never move
    ///         another minter's tracked principal.
    ///
    ///         Two minters share a vault. The attacker runs the markdown cycle.
    ///         If the averaged cost basis leaks across books, the honest
    ///         minter's principal — or the vault-level total — moves without the
    ///         honest minter doing anything.
    function test_R22_AttackerCannotMoveAnotherMintersPrincipal() public {
        _allocate(HONEST, PRINCIPAL);
        uint256 honestBefore = allocator.principalOf(HONEST, address(vault));

        _allocate(ATTACKER, PRINCIPAL);
        for (uint256 i = 0; i < 6; i++) {
            uint256 book = venue.totalAssets();
            if (book > 1) venue.markDown((book * 90) / 100);
            if (registry.trackedAum(address(vault)) + 1000e18 > registry.aumCap(address(vault))) break;
            uint256 got = _allocate(ATTACKER, 1000e18);
            if (got == 0) break;
            _unwind(ATTACKER, got);
        }

        assertEq(
            allocator.principalOf(HONEST, address(vault)),
            honestBefore,
            "R22: the attacker's cycle moved an untouched minter's principal"
        );
        assertGe(
            registry.trackedAum(address(vault)),
            honestBefore,
            "R22: vault-level tracked AUM fell below the honest minter's untouched principal"
        );
    }

    /// @notice Splitting a full exit may introduce charge-side ceil rounding,
    ///         but consuming the final share must still zero every basis book.
    function test_R22_SplitAndSingleFullExitBothZeroPrincipal() public {
        uint256 sharesA = _allocate(ATTACKER, PRINCIPAL);
        uint256 snap = vm.snapshotState();

        // Path 1: one exit of everything.
        _unwind(ATTACKER, sharesA);
        uint256 trackedSingle = registry.trackedAum(address(vault));

        // Path 2: seven slices, then the exact remainder.
        vm.revertToState(snap);
        uint256 slice = sharesA / 8;
        for (uint256 i = 0; i < 7; i++) {
            _unwind(ATTACKER, slice);
        }
        _unwind(ATTACKER, allocator.shareOf(ATTACKER, address(vault)));
        uint256 trackedSplit = registry.trackedAum(address(vault));

        assertEq(trackedSingle, 0, "R22: single full exit left principal");
        assertEq(trackedSplit, 0, "R22: split full exit left principal");
        assertEq(allocator.principalOf(ATTACKER, address(vault)), 0, "allocator basis survived split exit");
        assertEq(vault.depositPrincipal(ATTACKER), 0, "vault basis survived split exit");
    }

    /// @notice Sequence detector: allocations add exact principal, burns remove
    ///         ceil-rounded share-pro-rata principal, and marks change neither.
    function testFuzz_R22_LedgerTracksShareBasisAcrossSequences(uint256[8] calldata seeds) public {
        uint256 expectedPrincipal;
        for (uint256 i = 0; i < 8; i++) {
            uint256 s = seeds[i];
            uint256 action = s % 3;

            if (action == 0) {
                uint256 amount = bound(s, 1e18, 500_000e18);
                if (usdc.balanceOf(ATTACKER) < amount) continue;
                if (registry.trackedAum(address(vault)) + amount > registry.aumCap(address(vault))) continue;
                if (_allocate(ATTACKER, amount) == 0) continue;
                expectedPrincipal += amount;
            } else if (action == 1) {
                uint256 held = allocator.shareOf(ATTACKER, address(vault));
                if (held == 0) continue;
                uint256 want = bound(s, 1, held);
                uint256 debit =
                    want == held ? expectedPrincipal : Math.mulDiv(expectedPrincipal, want, held, Math.Rounding.Ceil);
                vm.prank(ATTACKER);
                try allocator.unwind(address(vault), want) returns (uint256) {
                    expectedPrincipal -= debit;
                } catch {}
            } else {
                uint256 book = venue.totalAssets();
                if (book > 1) venue.markDown(bound(s, 1, book - 1));
            }

            assertEq(
                allocator.principalOf(ATTACKER, address(vault)),
                expectedPrincipal,
                "R22: allocator departed from ghost share basis"
            );
            assertEq(vault.depositPrincipal(ATTACKER), expectedPrincipal, "R22: vault basis departed from ghost");
            assertEq(registry.trackedAum(address(vault)), expectedPrincipal, "R22: registry basis departed from ghost");
        }
    }
}
