// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {CuratorRegistry} from "../../contracts/CuratorRegistry.sol";
import {CuratorAllocator} from "../../contracts/CuratorAllocator.sol";
import {CuratorVault} from "../../contracts/vaults/CuratorVault.sol";
import {CuratorVaultFactory} from "../../contracts/CuratorVaultFactory.sol";
import {RedemptionEngine} from "../../contracts/RedemptionEngine.sol";
import {Mintable, DrawSeam, RevDistSink} from "../RedemptionEngineIntegration.t.sol";
import {MarkableVenue} from "./R15TrackedAum.t.sol";

/// @title  R22 — can the venue mark re-enter the ledger through share price?
/// @notice FALSIFICATION ATTEMPT against the claim made when `CuratorAllocator`
///         landed: "unwind's pro-rata principal debit only ever errs on the
///         over-stated side, which is safe."
///
///         THE SUSPICION. `principalOf[minter][vault]` is a single AVERAGED
///         scalar and `unwind` debits `principal × shares / held`. The principal
///         is mark-free — that was the R15 fix. But `held` is NOT: the shares a
///         given allocation buys are `amount / sharePrice`, and share price is
///         `totalAssets / totalSupply`, i.e. the curator-chosen venue mark. So
///         marking the venue DOWN before allocating buys more shares per unit of
///         principal, skewing the average cost basis, skewing the debit.
///
///         If that is real, R15 is reborn through a different door: the attacker
///         cannot write the ledger, but can still move it with a mark.
///
///         Each test states the property it is trying to BREAK. A pass here is
///         a real negative result, not a tautology — `test_R22_ProbeIsLive`
///         proves the attack machinery actually moves the numbers it claims to.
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

        factory = new CuratorVaultFactory();
        registry = new CuratorRegistry(OWNER, GOV, IERC20(address(cdt)));
        engine = new RedemptionEngine(address(registry), address(cdt), address(usdc), address(usdc));
        allocator = new CuratorAllocator(registry, address(cdt), address(usdc));
        vm.startPrank(OWNER);
        registry.initialize(address(revdist), address(factory), address(engine), address(allocator));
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
        uint256 sharesAtPar = vault.previewDeposit(1_000e18);

        venue.markDown((venue.totalAssets() * 99) / 100);
        uint256 sharesAfterMarkdown = vault.previewDeposit(1_000e18);

        assertGt(
            sharesAfterMarkdown,
            sharesAtPar * 10,
            "PROBE DEAD: a 99% venue markdown did not materially change share price"
        );
    }

    // =================================================================
    // THE ATTACK — mark down, allocate dust, unwind the cheap shares
    // =================================================================

    /// @notice PROPERTY UNDER ATTACK: tracked AUM must never fall far below the
    ///         principal the protocol actually routed in and has not returned.
    ///
    ///         Attack: allocate 1M honestly. Then repeatedly (a) mark the venue
    ///         down, (b) allocate a dust amount — which now buys a huge share
    ///         count at the depressed price — and (c) unwind exactly those dust
    ///         shares. Each cycle the averaged cost basis debits far more
    ///         principal than the dust actually cost, so `trackedAum` should
    ///         collapse while ~1M of real capital never left the vault.
    ///
    ///         A smaller denominator means a LARGER `realizedRate`, a HIGHER
    ///         bucket, and a later redemption — the R15 prize, reached without
    ///         ever writing the ledger.
    function test_R22_MarkdownCannotDrainTrackedAumViaCostBasis() public {
        _allocate(ATTACKER, PRINCIPAL);
        assertEq(registry.trackedAum(address(vault)), PRINCIPAL, "precondition: 1M routed");

        uint256 returnedToAttacker;
        for (uint256 i = 0; i < 12; i++) {
            uint256 book = venue.totalAssets();
            if (book > 1) venue.markDown((book * 99) / 100);

            uint256 dust = 1_000e18;
            if (registry.trackedAum(address(vault)) + dust > registry.aumCap(address(vault))) break;
            uint256 got = _allocate(ATTACKER, dust);
            if (got == 0) break;
            returnedToAttacker += _unwind(ATTACKER, got);
        }

        uint256 tracked = registry.trackedAum(address(vault));
        uint256 routedNet = allocator.principalOf(ATTACKER, address(vault));

        // The allocator's own book and the registry must agree — if they drift,
        // one of them is lying about how much principal is outstanding.
        assertEq(tracked, routedNet, "R22: registry ledger drifted from the allocator's own book");

        // The real question: has the ledger collapsed relative to capital that
        // was routed in and never came back out?
        assertGe(
            tracked + returnedToAttacker + 1e18,
            PRINCIPAL,
            "R22: cost-basis averaging let a venue markdown drain tracked AUM without returning the capital"
        );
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
            if (registry.trackedAum(address(vault)) + 1_000e18 > registry.aumCap(address(vault))) break;
            uint256 got = _allocate(ATTACKER, 1_000e18);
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

    /// @notice PROPERTY UNDER ATTACK: splitting an exit must not change the
    ///         total principal debited. If N small unwinds debit more than one
    ///         big unwind of the same shares, the split is free ledger drainage.
    function test_R22_SplitExitDebitsNoMoreThanSingleExit() public {
        uint256 sharesA = _allocate(ATTACKER, PRINCIPAL);
        uint256 snap = vm.snapshotState();

        // Path 1: one exit of everything.
        _unwind(ATTACKER, sharesA);
        uint256 trackedSingle = registry.trackedAum(address(vault));

        // Path 2: the same shares, drained in eight slices.
        vm.revertToState(snap);
        uint256 slice = sharesA / 8;
        for (uint256 i = 0; i < 8; i++) {
            _unwind(ATTACKER, slice);
        }
        uint256 trackedSplit = registry.trackedAum(address(vault));

        assertGe(
            trackedSplit,
            trackedSingle,
            "R22: slicing the exit debited MORE principal than one exit of the same shares"
        );
    }

    /// @notice PROPERTY UNDER ATTACK (fuzz): across arbitrary interleavings of
    ///         allocate / unwind / venue re-marks, the ledger must stay pinned
    ///         to the allocator's own book AND bounded on BOTH sides.
    ///
    ///         The lower bound is the one that matters and the one I originally
    ///         omitted. My first version of this fuzz asserted only
    ///         `tracked <= routed` — an upper bound, i.e. a bound in the SAFE
    ///         direction — so it passed while the markdown attack was draining
    ///         the ledger to dust. A one-sided invariant cannot catch a
    ///         one-sided attack; the exploitable direction is DOWN.
    function testFuzz_R22_LedgerBoundedOnBothSides(uint256[8] calldata seeds) public {
        uint256 routedTotal;
        uint256 returnedTotal;
        for (uint256 i = 0; i < 8; i++) {
            uint256 s = seeds[i];
            uint256 action = s % 3;

            if (action == 0) {
                uint256 amount = bound(s, 1e18, 500_000e18);
                if (usdc.balanceOf(ATTACKER) < amount) continue;
                if (registry.trackedAum(address(vault)) + amount > registry.aumCap(address(vault))) continue;
                if (_allocate(ATTACKER, amount) == 0) continue;
                routedTotal += amount;
            } else if (action == 1) {
                uint256 held = allocator.shareOf(ATTACKER, address(vault));
                if (held == 0) continue;
                uint256 want = bound(s, 1, held);
                vm.prank(ATTACKER);
                try allocator.unwind(address(vault), want) returns (uint256 got) {
                    returnedTotal += got;
                } catch {}
            } else {
                uint256 book = venue.totalAssets();
                if (book > 1) venue.markDown(bound(s, 1, book - 1));
            }
        }

        assertEq(
            registry.trackedAum(address(vault)),
            allocator.principalOf(ATTACKER, address(vault)),
            "R22: registry ledger and allocator book diverged"
        );
        assertLe(
            registry.trackedAum(address(vault)),
            routedTotal,
            "R22 (upper): tracked AUM exceeds the principal ever routed in"
        );
        // THE LOAD-BEARING ONE. Principal may only leave the ledger to the
        // extent tokens actually left the protocol. A markdown is not a
        // withdrawal, so no sequence of re-marks may open a gap here.
        assertGe(
            registry.trackedAum(address(vault)) + returnedTotal + 1e18,
            routedTotal,
            "R22 (lower): tracked AUM fell below routed-minus-returned - a mark drained the ledger"
        );
    }
}
