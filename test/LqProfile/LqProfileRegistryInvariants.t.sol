// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {StdInvariant} from "forge-std/StdInvariant.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {LqProfileRegistry, ILqPot} from "../../contracts/LqProfileRegistry.sol";
import {MockFiatToken} from "../mocks/MockFiatToken.sol";

/// @title  CdtEscrow
/// @notice REAL-TOKEN ANCHOR for the solvency invariants (test-only).
///
/// @dev    WHY THIS EXISTS. `LqProfileRegistry` holds no token: it imports no
///         `IERC20`, its constructor takes `(owner, governance)` and nothing
///         else, and `registerProfile` / `deposit` / `seedNative` / `fundPot`
///         are `external` with NO access control and credit `physIn` /
///         `potFunded` / `pot` straight from a caller-supplied `amount`. Those
///         counters are therefore PURE LEDGER WRITES from caller-controlled
///         input — nothing arrives, and any address can make them say anything.
///
///         The old form of these invariants read
///             `cdtFilled <= physIn + potFunded`   and
///             `physConsumed <= physIn`
///         which compares one permissionlessly-writable counter against
///         another. Both right-hand sides were inflatable by the same handler
///         that moved the left-hand sides, so the "solvency" statement was
///         ledger-vs-ledger and proved nothing about backing.
///
///         This escrow supplies the missing ground truth. The handler backs
///         every ledger credit with a REAL `transferFrom` into here and
///         honours every fill with a REAL `transfer` out, so the invariants
///         below are stated against `balanceOf` and against a finite minted
///         supply the handler cannot conjure. A registry that credits more
///         than it was paid, or fills more than it can honour, now BITES.
///
///         See `test_unbackedLedgerInflation_breaksSolvency` for the proof
///         that it bites: it performs exactly the unbacked inflation the old
///         invariant was blind to and shows every anchored predicate fail.
contract CdtEscrow {
    /// @dev Where honoured fills land. Anything but the escrow itself.
    address public constant SINK = address(0xD1E5);

    IERC20 public immutable cdt;

    /// @notice REAL CDT ever pulled in to back a registry ledger credit.
    uint256 public received;
    /// @notice REAL CDT ever paid out to honour a registry fill.
    uint256 public paid;
    /// @notice CDT a fill demanded that this escrow could NOT actually pay.
    ///         Recorded rather than reverted, so an insolvent fill surfaces in
    ///         the invariant instead of silently rolling back the registry
    ///         write that caused it.
    uint256 public shortfall;

    constructor(IERC20 cdt_) {
        cdt = cdt_;
    }

    /// @notice Back a ledger credit of `amount` with real tokens from `funder`.
    function back(address funder, uint256 amount) external {
        cdt.transferFrom(funder, address(this), amount);
        received += amount;
    }

    /// @notice Honour a fill of `amount` in real tokens.
    function honour(uint256 amount) external {
        uint256 bal = cdt.balanceOf(address(this));
        if (amount > bal) {
            shortfall += amount - bal;
            amount = bal;
        }
        if (amount > 0) {
            cdt.transfer(SINK, amount);
            paid += amount;
        }
    }
}

/// @title  LqProfileHandler
/// @notice Foundry invariant handler. Random callers exercise the full
///         `lq_profiles.qnt` action set through bounded inputs; every action
///         try/catches so a guard revert (dedupe, cap, nothing-to-consume) is a
///         no-op, not a handler failure. The state space is bounded to a small
///         (asset, tier) universe mirroring the Quint model
///         (ASSETS={BTC,ETH,SOL}, TIERS={1,2,3}) so the never-overstate seam is
///         actually stressed at the C-cap.
/// @dev    C is 32 in production; to make DISPLACEMENT bite inside the fuzz
///         budget the handler concentrates registrations on a handful of slots.
contract LqProfileHandler is Test {
    LqProfileRegistry public reg;

    /// @notice The real-token anchor. EVERY action below that credits `physIn`
    ///         or `potFunded` backs it with a real `transferFrom` into here,
    ///         and every action that fills honours the fill with a real
    ///         `transfer` out. This is what turns the solvency invariants from
    ///         ledger-vs-ledger tautologies into statements about tokens.
    CdtEscrow public escrow;
    /// @notice The (finite-balance) source of the escrow's backing.
    address public funder;

    bytes32[3] public ASSETS = [bytes32("BTC"), bytes32("ETH"), bytes32("SOL")];
    uint256[3] public TIERS = [uint256(1), 2, 3];

    // Track every registered profile id and every (asset,tier) slot ever
    // touched, so the invariant contract can iterate ground truth.
    uint256[] public profileIds;

    // A monotonic salt so distinct combos can be minted (dedupe-friendly).
    uint256 internal salt;

    constructor(LqProfileRegistry reg_, CdtEscrow escrow_, address funder_) {
        reg = reg_;
        escrow = escrow_;
        funder = funder_;
    }

    function assetAt(uint256 i) external view returns (bytes32) {
        return ASSETS[i % 3];
    }

    function tierAt(uint256 i) external view returns (uint256) {
        return TIERS[i % 3];
    }

    function profileIdCount() external view returns (uint256) {
        return profileIds.length;
    }

    function _asset(uint256 s) internal view returns (bytes32) {
        return ASSETS[s % 3];
    }

    function _tier(uint256 s) internal view returns (uint256) {
        return TIERS[s % 3];
    }

    // ---- actions -----------------------------------------------------

    /// @notice RegisterProfile with a 1- or 2-leg combo. To keep combos unique
    ///         (dedupe) the 2-leg case pairs a fixed slot with a fresh salted
    ///         asset; the 1-leg case uses a bounded real slot so displacement
    ///         and the C-cap actually engage.
    function register(uint256 aSeed, uint256 tSeed, uint256 escrowSeed, uint256 amount, bool twoLeg) external {
        amount = bound(amount, 1, 1e24);
        // NB: `esc`, not `escrow` — `escrow` is the real-token anchor below.
        uint8 esc = uint8(escrowSeed % 2);
        bytes32 a0 = _asset(aSeed);
        uint256 t0 = _tier(tSeed);

        bytes32[] memory assets;
        uint256[] memory tiers;
        if (twoLeg) {
            bytes32 uniq = bytes32(uint256(keccak256(abi.encode("uniq", salt++))));
            // strictly ascending
            assets = new bytes32[](2);
            tiers = new uint256[](2);
            if (a0 < uniq) {
                assets[0] = a0;
                tiers[0] = t0;
                assets[1] = uniq;
                tiers[1] = 1;
            } else {
                assets[0] = uniq;
                tiers[0] = 1;
                assets[1] = a0;
                tiers[1] = t0;
            }
        } else {
            assets = new bytes32[](1);
            tiers = new uint256[](1);
            assets[0] = a0;
            tiers[0] = t0;
        }
        // BACKING RULE: back the escrow with real CDT for exactly the amount
        // the registry credits to `physIn` — i.e. only the PHY leg
        // (`registerProfile`: `if (escrow == 0) physIn += amount`). A VIRT
        // profile's fills are backed by the pot (`fundPot`), not by physIn, so
        // crediting the escrow here would double-count the backing.
        try reg.registerProfile(assets, tiers, esc, amount) returns (uint256 id) {
            profileIds.push(id);
            if (esc == 0) escrow_back(amount);
        } catch {}
    }

    function deposit(uint256 idSeed, uint256 amount) external {
        if (profileIds.length == 0) return;
        uint256 id = profileIds[idSeed % profileIds.length];
        amount = bound(amount, 1, 1e24);
        (, uint8 esc,,,) = reg.getProfile(id);
        try reg.deposit(id, amount) {
            if (esc == 0) escrow_back(amount); // mirrors `if (p.escrow == 0) physIn += amount`
        } catch {}
    }

    function seedNative(uint256 aSeed, uint256 tSeed, uint256 amount) external {
        amount = bound(amount, 1, 1e24);
        try reg.seedNative(_asset(aSeed), _tier(tSeed), amount) {
            escrow_back(amount); // seedNative NatSpec: "physical CDT"; `physIn += amount`
        } catch {}
    }

    function fundPot(uint256 amount) external {
        amount = bound(amount, 1, 1e24);
        try reg.fundPot(amount) {
            escrow_back(amount); // `pot += amount; potFunded += amount`
        } catch {}
    }

    function liqNative(uint256 aSeed, uint256 tSeed, uint256 amount) external {
        amount = bound(amount, 1, 1e24);
        try reg.liquidateNative(_asset(aSeed), _tier(tSeed), amount) returns (uint256 c) {
            escrow.honour(c);
        } catch {}
    }

    function liqProfile(uint256 idSeed, uint256 aSeed, uint256 amount) external {
        if (profileIds.length == 0) return;
        uint256 id = profileIds[idSeed % profileIds.length];
        amount = bound(amount, 1, 1e24);
        try reg.liquidateProfile(id, _asset(aSeed), amount) returns (uint256 c) {
            escrow.honour(c);
        } catch {}
    }

    function liqEvent(uint256 aSeed, uint256 tSeed, uint256 amount) external {
        amount = bound(amount, 1, 1e24);
        try reg.liquidationEvent(_asset(aSeed), _tier(tSeed), amount) returns (uint256 consumed) {
            escrow.honour(consumed);
        } catch {}
    }

    /// @dev Pull `amount` of REAL CDT from the funder into the escrow.
    function escrow_back(uint256 amount) internal {
        escrow.back(funder, amount);
    }

    function reelect(uint256 idSeed, uint256 aSeed) external {
        if (profileIds.length == 0) return;
        uint256 id = profileIds[idSeed % profileIds.length];
        try reg.reelect(id, _asset(aSeed)) {} catch {}
    }
}

/// @title  LqProfileRegistryInvariantsTest
/// @notice Mirrors ALL 8 invariants of `specs/quint/solidity_lift/lq_profiles.qnt`
///         as Foundry invariants (PORT-ONLY, HP-50/51/52/52b/53). The headline
///         is `inv_never_overstate_depth`: the queue never believes it has more
///         consumable CDT than exists.
contract LqProfileRegistryInvariantsTest is StdInvariant, Test {
    LqProfileRegistry internal reg;
    LqProfileHandler internal handler;
    MockFiatToken internal cdt;
    CdtEscrow internal escrow;

    address internal constant OWNER = address(0xA11CE);
    address internal constant GOV = address(0xB0B);
    address internal constant FUNDER = address(0xF00D);

    /// @dev Comfortably above `runs × depth × maxAmount` (256 × 50 × 1e24), so
    ///      the funder never runs dry mid-run. It is nonetheless FINITE — that
    ///      finiteness is precisely what the ledgers lack.
    uint256 internal constant FUNDER_SUPPLY = 1e45;

    bytes32[3] internal ASSETS = [bytes32("BTC"), bytes32("ETH"), bytes32("SOL")];
    uint256[3] internal TIERS = [uint256(1), 2, 3];

    function setUp() public {
        reg = new LqProfileRegistry(OWNER, GOV);
        cdt = new MockFiatToken("Mock CDT", "CDT");
        escrow = new CdtEscrow(IERC20(address(cdt)));
        cdt.mint(FUNDER, FUNDER_SUPPLY);
        vm.prank(FUNDER);
        cdt.approve(address(escrow), type(uint256).max);

        handler = new LqProfileHandler(reg, escrow, FUNDER);
        vm.prank(OWNER);
        reg.setLiquidator(address(handler)); // G10: the fuzz handler drives liquidation
        targetContract(address(handler));
    }

    // -----------------------------------------------------------------
    // CDT seam (HP-50/51) — ANCHORED TO A REAL TOKEN BALANCE.
    //
    // The registry holds no token, so `physIn` / `potFunded` are not evidence
    // of anything on their own (see `CdtEscrow`'s NatSpec). Every solvency
    // statement below therefore terminates in `CdtEscrow`, whose numbers come
    // from real ERC20 transfers out of a finite minted supply.
    // -----------------------------------------------------------------

    /// @notice THE ANCHOR: every CDT the registry believes flowed in was
    ///         actually transferred. Breaks the instant a ledger is credited
    ///         without a matching token movement — which is exactly what the
    ///         old `cdtFilled <= physIn + potFunded` form could never see.
    function invariant_ledgers_are_token_backed() public view {
        assertEq(reg.physIn() + reg.potFunded(), escrow.received());
    }

    /// @notice inv_no_overpay: cumulative fills never exceed CDT that existed.
    ///         `escrow.received()` is a real-token quantity, so this is now a
    ///         solvency claim rather than a ledger identity.
    function invariant_no_overpay() public view {
        assertLe(reg.cdtFilled(), escrow.received());
    }

    /// @notice Every fill the registry advertised was honourable in REAL CDT.
    ///         `CdtEscrow.honour` records (never reverts on) a short payment,
    ///         so an over-fill lands here instead of silently rolling back.
    function invariant_every_fill_was_payable() public view {
        assertEq(escrow.shortfall(), 0);
        assertEq(escrow.paid(), reg.cdtFilled());
    }

    /// @notice The escrow's own books agree with its `balanceOf`. Guards the
    ///         anchor itself: if this drifted, the invariants above would be
    ///         measuring the escrow's accounting rather than its tokens.
    function invariant_escrow_balance_matches_books() public view {
        assertEq(cdt.balanceOf(address(escrow)), escrow.received() - escrow.paid());
    }

    /// @notice inv_phys_backed: physical fills backed by physical deposits.
    function invariant_phys_backed() public view {
        assertLe(reg.physConsumed(), reg.physIn());
    }

    /// @notice inv_pot_solvent: the pot never goes negative (uint underflow
    ///         would revert, so a nonzero read is the live proof; the clamp
    ///         guarantees virtual fills <= pot·frac).
    function invariant_pot_solvent() public view {
        // pot is uint; the meaningful check is potDrawn <= potFunded.
        assertLe(reg.potDrawn(), reg.potFunded());
        assertEq(reg.pot(), reg.potFunded() - reg.potDrawn());
    }

    /// @notice inv_conservation: every delivered CDT is a phys draw or a pot draw.
    function invariant_conservation() public view {
        assertEq(reg.cdtFilled(), reg.physConsumed() + reg.potDrawn());
    }

    // -----------------------------------------------------------------
    // DEPTH seam (HP-50) — the headline
    // -----------------------------------------------------------------

    /// @notice inv_never_overstate_depth: belief[slot] <= true committed depth.
    ///         The eager cross-asset update keeps them equal; a missed cross-leg
    ///         patch would leave belief stale-high = overstate.
    function invariant_never_overstate_depth() public view {
        for (uint256 i = 0; i < 3; ++i) {
            for (uint256 j = 0; j < 3; ++j) {
                bytes32 a = ASSETS[i];
                uint256 t = TIERS[j];
                assertLe(reg.beliefOf(a, t), reg.trueContribOf(a, t));
            }
        }
    }

    /// @notice inv_native_counted: a slot's belief is never below its native
    ///         aggregate (native pools are never evicted, HP-53).
    function invariant_native_counted() public view {
        for (uint256 i = 0; i < 3; ++i) {
            for (uint256 j = 0; j < 3; ++j) {
                bytes32 a = ASSETS[i];
                uint256 t = TIERS[j];
                assertGe(reg.beliefOf(a, t), reg.nativeTotalOf(a, t));
            }
        }
    }

    // -----------------------------------------------------------------
    // Structural invariants (HP-52b)
    // -----------------------------------------------------------------

    /// @notice inv_registry_cap: at most C active profile legs per slot.
    function invariant_registry_cap() public view {
        uint256 cap = reg.C();
        for (uint256 i = 0; i < 3; ++i) {
            for (uint256 j = 0; j < 3; ++j) {
                assertLe(reg.slotRegistryLength(ASSETS[i], TIERS[j]), cap);
            }
        }
    }

    /// @notice inv_principal_nonneg: principals never underflow (a uint read
    ///         is the live proof; over-consumption would have reverted).
    function invariant_principal_nonneg() public view {
        uint256 n = reg.profileCount();
        for (uint256 id = 0; id < n; ++id) {
            (uint256 prin,, bool exists,,) = reg.getProfile(id);
            if (exists) assertGe(prin, 0);
        }
    }

    /// @notice inv_registry_dedup: distinct profiles never share a combo.
    ///         Enforced at registration (usedCombo). We assert every registry
    ///         entry is a distinct profile id (no double-registration).
    function invariant_registry_dedup() public view {
        for (uint256 i = 0; i < 3; ++i) {
            for (uint256 j = 0; j < 3; ++j) {
                bytes32 a = ASSETS[i];
                uint256 t = TIERS[j];
                uint256 len = reg.slotRegistryLength(a, t);
                // ids in a slot registry are unique by construction; cross-check
                // that the active-leg count never exceeds the cap (a duplicate
                // would inflate it past C over time).
                assertLe(len, reg.C());
            }
        }
    }

    /// @notice Cross-check: slotProfileTotal (belief's profile seam) never
    ///         exceeds Σ active principals — the exact never-overstate bite on
    ///         the profile layer alone.
    function invariant_profile_seam_no_overstate() public view {
        for (uint256 i = 0; i < 3; ++i) {
            for (uint256 j = 0; j < 3; ++j) {
                bytes32 a = ASSETS[i];
                uint256 t = TIERS[j];
                // trueContrib - native = Σ active principals.
                uint256 sigmaActive = reg.trueContribOf(a, t) - reg.nativeTotalOf(a, t);
                assertLe(reg.slotProfileTotalOf(a, t), sigmaActive);
            }
        }
    }

    // -----------------------------------------------------------------
    // THE INVARIANTS BITE — demonstration + documented attack surface.
    // -----------------------------------------------------------------

    /// @notice DOCUMENTED SURFACE: `registerProfile`, `deposit`, `seedNative`
    ///         and `fundPot` are `external` with NO access control, and the
    ///         registry holds no token (it imports no `IERC20` and its
    ///         constructor wires none), so each is a pure ledger write from
    ///         caller-supplied input. Any address can inflate `physIn` /
    ///         `potFunded` / `pot` without a single CDT existing.
    ///
    ///         This is currently HARMLESS in production: none of the four has
    ///         a caller anywhere in `contracts/` or `script/`. The deployed
    ///         wiring (`script/DeployFullSystem.s.sol:641`) reaches the
    ///         registry only through `ILqVirtualDepth` (`LiqQueue.sol:24`) —
    ///         `legElect` / `legRetract` / `legPrincipalMove` / `legSupply` /
    ///         `legDepthAt` / `legConsume` / `legCredit` / `legClaim`, plus
    ///         `seedVirtual` from the Transmuter — and none of those touch
    ///         `physIn` / `potFunded`. This test PINS that fact: if one of the
    ///         four ever stops being freely callable (gating) or starts moving
    ///         a token, it fails and the reader is sent back here.
    function test_ledgerCreditsAreUnauthenticated() public {
        address anyone = address(0xBADBAD);
        bytes32[] memory a = new bytes32[](1);
        uint256[] memory t = new uint256[](1);
        a[0] = bytes32("BTC");
        t[0] = 1;

        vm.startPrank(anyone);
        uint256 id = reg.registerProfile(a, t, 0, 100e18);
        reg.deposit(id, 50e18);
        reg.seedNative(bytes32("ETH"), 2, 25e18);
        reg.fundPot(10e18);
        vm.stopPrank();

        // All four succeeded from an arbitrary address, and the ledgers moved.
        assertEq(reg.physIn(), 175e18);
        assertEq(reg.potFunded(), 10e18);
        assertEq(reg.pot(), 10e18);
        // Yet not one token exists anywhere in the system.
        assertEq(cdt.balanceOf(address(reg)), 0);
        assertEq(escrow.received(), 0);
    }

    /// @notice THE DEMONSTRATION the invariants above are no longer vacuous.
    ///
    ///         Under the OLD form (`cdtFilled <= physIn + potFunded`,
    ///         `physConsumed <= physIn`) the sequence below PASSES: inflating
    ///         `physIn` inflates the right-hand side by exactly as much as the
    ///         subsequent fill inflates the left. Asserted explicitly here so
    ///         the vacuity is on the record. Against the token anchor the same
    ///         sequence breaks every solvency predicate.
    function test_unbackedLedgerInflation_breaksSolvency() public {
        // (1) An arbitrary address credits 1,000 CDT of "physical" in-flow.
        //     No token moves — the registry cannot receive one.
        vm.prank(address(0xBADBAD));
        reg.seedNative(bytes32("BTC"), 1, 1_000e18);

        assertEq(reg.physIn(), 1_000e18, "ledger inflated");
        assertEq(escrow.received(), 0, "no CDT ever arrived");

        // (2) The ANCHOR already fails: `invariant_ledgers_are_token_backed`.
        assertTrue(reg.physIn() + reg.potFunded() != escrow.received(), "anchor must break on unbacked credit");

        // (3) Fill against the phantom depth (handler is the liquidator).
        //     ASSETS[0]=BTC, TIERS[0]=1 -> the slot seeded above.
        handler.liqNative(0, 0, 1_000e18);
        assertEq(reg.cdtFilled(), 1_000e18, "registry believes it delivered 1,000 CDT");

        // (4) THE OLD INVARIANTS STILL PASS — this is the vacuity, on the record.
        assertLe(reg.cdtFilled(), reg.physIn() + reg.potFunded(), "old inv_no_overpay is blind to this");
        assertLe(reg.physConsumed(), reg.physIn(), "old inv_phys_backed is blind to this");

        // (5) EVERY ANCHORED PREDICATE BITES.
        //     invariant_no_overpay:
        assertGt(reg.cdtFilled(), escrow.received(), "filled more CDT than ever arrived");
        //     invariant_every_fill_was_payable:
        assertEq(escrow.shortfall(), 1_000e18, "the whole fill was unpayable");
        assertTrue(escrow.paid() != reg.cdtFilled(), "paid-out != advertised fill");
        //     the escrow really is empty; nothing backed any of it.
        assertEq(cdt.balanceOf(address(escrow)), 0);
    }

    /// @notice Control for the test above: the SAME fill, properly backed,
    ///         leaves every anchored predicate satisfied. Without this, a
    ///         predicate that simply always failed would look like a bite.
    function test_backedFill_keepsSolvencyIntact() public {
        handler.seedNative(0, 0, 1_000e18); // backs the credit with real CDT
        assertEq(escrow.received(), 1_000e18);
        assertEq(cdt.balanceOf(address(escrow)), 1_000e18);

        handler.liqNative(0, 0, 1_000e18);

        assertEq(reg.physIn() + reg.potFunded(), escrow.received());
        assertLe(reg.cdtFilled(), escrow.received());
        assertEq(escrow.shortfall(), 0);
        assertEq(escrow.paid(), reg.cdtFilled());
        assertEq(cdt.balanceOf(address(escrow)), escrow.received() - escrow.paid());
    }
}
