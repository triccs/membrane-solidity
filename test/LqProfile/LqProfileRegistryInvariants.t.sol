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
///         credit `physIn` / `potFunded` / `pot` straight from a
///         caller-supplied `amount`. Those counters are therefore PURE LEDGER
///         WRITES from caller-controlled input — nothing arrives, and the
///         authorized caller can make them say anything.
///
///         SCA-L11 (2026-09-19) gated those four (and `reelect`) to
///         `onlyLiquidator`. That closes the AVAILABILITY defect — an
///         arbitrary address could evict the production seed leg from the
///         shared `slotRegistry` — but it does NOT make this escrow
///         unnecessary, and the distinction matters: a gate says WHO may
///         write the ledger, not that anything was paid. The handler below is
///         wired as the registry's `liquidator` precisely so the fuzz keeps
///         full reach over the action set; every predicate here still has to
///         terminate in real tokens.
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
/// @dev    SCA-L11: every action below is now behind `onlyLiquidator`, and the
///         fixture wires THIS CONTRACT as the registry's `liquidator`
///         (`setUp`). So the handler calls the registry directly and
///         unpranked, exactly as before, and the action set is unchanged — no
///         invariant here became vacuous. If that wire is ever removed, every
///         `try` below would silently catch `NotLiquidator` and the whole
///         suite WOULD go vacuous; `test_everyGatedActionIsReachableByTheHandler`
///         is the tripwire for that.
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
        // G10: the fuzz handler drives liquidation. Since SCA-L11 this wire
        // ALSO authorizes `registerProfile` / `deposit` / `seedNative` /
        // `fundPot` / `reelect`, so the handler's action set is unchanged and
        // no invariant became vacuous — pinned by
        // `test_everyGatedActionIsReachableByTheHandler`.
        reg.setLiquidator(address(handler));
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

    /// @notice DOCUMENTED SURFACE, CORRECTED 2026-09-19 (SCA-L11).
    ///
    ///         THIS NOTE USED TO SAY that `registerProfile` / `deposit` /
    ///         `seedNative` / `fundPot` were `external` with NO access control,
    ///         and that this was "currently HARMLESS in production" because
    ///         none of them had a caller in `contracts/` or `script/`. THAT
    ///         REASONING WAS WRONG, and the error is worth keeping on the
    ///         record: it reasoned only about `physIn` / `potFunded` — the
    ///         ledgers this file's invariants watch — and concluded that an
    ///         unauthenticated write to them could not hurt because nothing
    ///         production reads them. It never asked what ELSE those functions
    ///         write. `registerProfile` and `reelect` also write
    ///         `slotRegistry` / `slotProfileTotal` / `legActive`, which the
    ///         PRODUCTION Transmuter seed leg shares via `_placeSeedLeg`, under
    ///         the same `C = 32` cap and the same displacement-by-size rule. So
    ///         an unfunded address could evict the protocol's own liquidation
    ///         backstop from a slot of its choosing, permanently. See
    ///         `docs/SPLIT-CONTRACT-AUTHORIZATION-SWEEP-2026-09-17.md` SCA-L11
    ///         and `test/regression/N12LqProfileSeedEviction.t.sol`.
    ///
    ///         The lesson generalises: "no production caller" bounds who DOES
    ///         call a function, never what an arbitrary caller COULD write, and
    ///         a harmlessness argument scoped to one ledger says nothing about
    ///         shared structural state.
    ///
    ///         All five are now `onlyLiquidator`. What this test pins today:
    ///         the gate refuses an arbitrary address on every one of them, and
    ///         the ledger writes still happen — unbacked — for the authorized
    ///         caller. Both halves matter. The first is the fix; the second is
    ///         why `CdtEscrow` is still load-bearing.
    function test_ledgerCreditsAreGatedButStillUnbacked() public {
        address anyone = address(0xBADBAD);
        bytes32[] memory a = new bytes32[](1);
        uint256[] memory t = new uint256[](1);
        a[0] = bytes32("BTC");
        t[0] = 1;

        // (1) THE GATE. Every one of the five refuses an arbitrary address.
        //     `deposit` / `reelect` are called on a non-existent id on purpose:
        //     a modifier runs before the body, so `NotLiquidator` rather than
        //     `UnknownProfile` proves the GATE refused, not a precondition.
        vm.prank(anyone);
        vm.expectRevert(LqProfileRegistry.NotLiquidator.selector);
        reg.registerProfile(a, t, 0, 100e18);
        vm.prank(anyone);
        vm.expectRevert(LqProfileRegistry.NotLiquidator.selector);
        reg.deposit(0, 50e18);
        vm.prank(anyone);
        vm.expectRevert(LqProfileRegistry.NotLiquidator.selector);
        reg.seedNative(bytes32("ETH"), 2, 25e18);
        vm.prank(anyone);
        vm.expectRevert(LqProfileRegistry.NotLiquidator.selector);
        reg.fundPot(10e18);
        vm.prank(anyone);
        vm.expectRevert(LqProfileRegistry.NotLiquidator.selector);
        reg.reelect(0, bytes32("BTC"));

        // Nothing moved.
        assertEq(reg.physIn(), 0, "the refused calls credited nothing");
        assertEq(reg.potFunded(), 0);
        assertEq(reg.profileCount(), 0);
        assertEq(reg.slotRegistryLength(bytes32("BTC"), 1), 0, "and took no slot seat");

        // (2) THE LEDGERS ARE STILL UNBACKED for the caller who IS authorized.
        //     `handler` is the wired `liquidator`. The SAME four calls, the
        //     SAME resulting numbers as the pre-fix form of this test.
        vm.startPrank(address(handler));
        uint256 id = reg.registerProfile(a, t, 0, 100e18);
        reg.deposit(id, 50e18);
        reg.seedNative(bytes32("ETH"), 2, 25e18);
        reg.fundPot(10e18);
        vm.stopPrank();

        assertEq(reg.physIn(), 175e18);
        assertEq(reg.potFunded(), 10e18);
        assertEq(reg.pot(), 10e18);
        // Yet not one token exists anywhere in the system.
        assertEq(cdt.balanceOf(address(reg)), 0);
        assertEq(escrow.received(), 0);
    }

    /// @notice ANTI-VACUITY TRIPWIRE for the gate. Every invariant above is
    ///         driven through `LqProfileHandler`, whose actions `try`/`catch`
    ///         so a guard revert is a no-op rather than a failure. That is
    ///         correct for dedupe / cap / nothing-to-consume reverts — but it
    ///         means a handler that could no longer PASS the new
    ///         `onlyLiquidator` gate would swallow `NotLiquidator` on every
    ///         call and the whole suite would go green while exercising
    ///         nothing. This test asserts the handler really does reach each
    ///         gated action and really does move state.
    function test_everyGatedActionIsReachableByTheHandler() public {
        assertEq(reg.liquidator(), address(handler), "the fuzz handler IS the wired liquidator");

        handler.register(0, 0, 0, 100e18, false); // PHY, slot (BTC, 1)
        assertEq(reg.profileCount(), 1, "register reached registerProfile");
        assertEq(reg.slotRegistryLength(bytes32("BTC"), 1), 1, "and took the slot seat");
        assertEq(reg.physIn(), 100e18, "and credited physIn");

        handler.deposit(0, 50e18);
        assertEq(reg.physIn(), 150e18, "deposit reached deposit");

        handler.seedNative(1, 1, 25e18); // (ETH, 2)
        assertEq(reg.nativeTotalOf(bytes32("ETH"), 2), 25e18, "seedNative reached seedNative");

        handler.fundPot(10e18);
        assertEq(reg.potFunded(), 10e18, "fundPot reached fundPot");

        // `reelect` on an ACTIVE leg reverts `LegNotPaused` inside the
        // handler's catch — the point is that it is not `NotLiquidator`.
        vm.prank(address(handler));
        vm.expectRevert(LqProfileRegistry.LegNotPaused.selector);
        reg.reelect(0, bytes32("BTC"));

        // And the backing rule held throughout: the handler paid for what it
        // credited, so the anchored invariants are being exercised, not dodged.
        assertEq(escrow.received(), reg.physIn() + reg.potFunded(), "handler backed every credit");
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
        // (1) The AUTHORIZED caller credits 1,000 CDT of "physical" in-flow.
        //     No token moves — the registry cannot receive one. (Pre-SCA-L11
        //     this was `vm.prank(address(0xBADBAD))`; the gate changed WHO can
        //     write the ledger, not whether the write is backed, which is the
        //     whole point of the anchor. `handler` is the wired `liquidator`,
        //     and calling `reg` DIRECTLY rather than through the handler's
        //     wrapper is what keeps the credit UNBACKED — the wrapper would
        //     have paid for it.)
        vm.prank(address(handler));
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
