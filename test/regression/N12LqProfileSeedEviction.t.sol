// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {LiqQueue} from "../../contracts/LiqQueue.sol";
import {LiquidationEscrow} from "../../contracts/LiquidationEscrow.sol";
import {Transmuter} from "../../contracts/Transmuter.sol";
import {LqProfileRegistry} from "../../contracts/LqProfileRegistry.sol";
import {TranchePotAdapter} from "../../contracts/TranchePotAdapter.sol";
import {MembraneToken} from "../../contracts/lib/Tokenfactory.sol";

import {MockCollateralI} from "../invariants/TransmuterInvariants.t.sol";

/// @title  SCA-L11 — REGRESSION. The `LqProfileRegistry` profile surface can no
///         longer evict the production liquidation backstop's seed leg.
///
/// @notice STATUS: FIXED 2026-09-19, owner-approved, option (1). This file was
///         the passing PoC of the live defect; it is now the inverted
///         regression that pins the fix. The FIXTURE, the ATTACK SEQUENCE and
///         the SUBJECT of every test below are unchanged — only the expected
///         OUTCOMES moved, exactly as the "WHICH ASSERTION FLIPS WHEN THE FIX
///         LANDS" block (kept verbatim in spirit below) predicted for option (1).
///
/// @notice THE FIX. All five standalone entrypoints
///         (`registerProfile` / `deposit` / `seedNative` / `fundPot` /
///         `reelect`) carry `onlyLiquidator`. In the deployed wiring
///         `liquidator` is the `LiqQueue`, whose `ILqVirtualDepth` view of the
///         registry does not declare those selectors, so the surface is
///         unreachable in production and `_placeSeedLeg` becomes the ONLY
///         writer of `slotRegistry`. One seed per slot (`seedIdPlus1` is
///         per-slot; the lazy create runs once) ⇒ `reg.length ∈ {0,1}`, never
///         `C` ⇒ the seed always takes `_placeSeedLeg`'s free branch and can
///         be neither displaced nor born paused.
///
/// @notice THE RULE. change-control N12 (owner ruling 2026-09-17): a contract
///         split off from another inherits the ORIGINAL contract's caller set.
///         Where the split leaves an entrypoint reachable by callers who could
///         never reach it before, the left-behind precondition has to be priced.
///
/// @notice THE ORIGIN. `LqProfileRegistry` is PORT-ONLY (no Rust analogue). It
///         was born as a STANDALONE "registry + invariant fuzz" harness
///         (`82905694`, 2026-07-21) whose `registerProfile` / `deposit` /
///         `seedNative` / `fundPot` / `reelect` WERE deliberately
///         permissionless and still deliberately pull NO token — `amount` is a
///         self-declared number and `Profile`/`Member` carry no owner field
///         (`contracts/LqProfileRegistry.sol:131-152, 370, 453, 496, 519, 803`).
///         The PRODUCTION leg book (`legElect`, `onlyLiquidator`) was merged
///         into the SAME contract later (`ed6b06a6`, 2026-07-25) and shares
///         `slotRegistry` / `slotProfileTotal` / `legActive` with the harness
///         surface — which is precisely why "permissionless" stopped being
///         safe, and what the 2026-09-19 gate closes. The sweep
///         `docs/SPLIT-CONTRACT-AUTHORIZATION-SWEEP-2026-09-17.md` (SCA-L11)
///         recorded that by CODE-TRACE ONLY; per the N10 rule ("I was wrong
///         every time I argued a security property instead of testing it")
///         that is not evidence. This file is the evidence.
///
/// @notice WHAT IT PINS. The chain the PoC walked, and where the gate now cuts
///         it. Left is the production seed path (untouched); right is the
///         attacker's path (severed at its first step).
///
///          production seed path          standalone registry path
///          ─────────────────────         ───────────────────────────────
///          Transmuter.toggleLqBid        <anyone>.registerProfile(...)
///            → LiqQueue.submitVirtualBid            │
///            → lqRegistry.legElect            onlyLiquidator  <-- THE FIX
///                (onlyLiquidator)               revert NotLiquidator
///            → _seedVirtual                         ╳  never reaches
///            → _placeSeedLeg                           slotRegistry
///                       │
///                 slotRegistry[_slot(asset,tier)] — now written by
///                 _placeSeedLeg ALONE, one entry per slot, so the
///                 C = 32 cap and `_smallest` displacement are
///                 structurally unreachable
///                       │
///                 legActive[seedId][asset] stays TRUE
///                       │
///                 _seedDepthOf → the full election
///                       │
///                 _legDepth(VIRT) = min(legSlotTotal, seedDepth) = SEED
///                       │
///                 legDepthAt / legSupply report the backstop ⇒
///                 LiqQueue.liquidate draws it on a real fill
///
/// @notice N10 ATTACKER DIRECTION AND COST. The adversary wants
///         `seedDepthOf(asset, tier)` — and therefore the queue's believed VIRT
///         depth at that tier — to move DOWN to ZERO, so a liquidation that
///         should have been absorbed by the Transmuter pot finds no bid and the
///         protocol eats the shortfall on a position it could have cleared. The
///         cost WAS 32 `registerProfile` calls' GAS AND NOTHING ELSE: the
///         contract pulls no token on any of the five entrypoints, so the
///         attacker's declared `1_000e18` principals were free. The fix does
///         not make the attack expensive — it makes it IMPOSSIBLE: the
///         unfunded-ledger property is untouched (these functions still pull
///         no token) and the caller gate is what removes the surface.
///         `test_SCA_L11_gatedSurface_theAttackNowReverts_andNothingIsWritten`
///         pins both halves.
///
/// @notice WHAT THIS IS NOT. It was never an overstatement/insolvency bug. The
///         fake profiles never entered the leg book (`legSlots`), so they were
///         never credited collateral and never drew pot CDT; `beliefOf <=
///         trueContribOf` held throughout. It was an AVAILABILITY defect
///         against our own backstop — which is why the G10 blessing in
///         `03-KNOWN-BY-DESIGN.md` did not cover it: that entry blessed
///         permissionless registration on the NEVER-OVERSTATE invariant, and
///         slot eviction is not an overstatement. That entry was corrected
///         when this fix landed.
///
/// @notice WHICH ASSERTION FLIPPED, AND WHY OPTION (1). The sweep recorded two
///         owner options: (1) gate the five standalone entrypoints to
///         `onlyLiquidator` / delete them from the deployed contract, or (2)
///         give the seed leg a reserved, non-evictable registry seat. OPTION
///         (1) SHIPPED, because production never calls any of the five — the
///         queue reaches this contract only through the leg-book side
///         (`legElect` / `legRetract` / `legPrincipalMove` / `legSupply` /
///         `legDepthAt` / `legConsume` / `legCredit` / `legClaim` /
///         `legClaimBid` / `biddingPrincipalOf` / `biddingEscrowTotalOf` /
///         `potUsable`) — so the gate REMOVES the surface, whereas a reserved
///         seat leaves an ungated writer of `slotRegistry` in place and adds
///         reservation bookkeeping that can itself be got wrong.
///
///         The four SEED tests below were predicted to move like this under
///         option (1), and DID:
///           * the 32 `registry.registerProfile(...)` calls in
///             `_spamSlotToCapacity` now REVERT, so that helper wraps each in
///             `vm.expectRevert(LqProfileRegistry.NotLiquidator.selector)`;
///           * the eviction-outcome assertions in the three non-control tests
///             collapsed to their "before" values — the seed is never
///             displaced, `seedDepthOf` stays `SEED`, `q.virtualDepthAt` stays
///             `SEED`, and `received == ESCROWED` became
///             `received == ESCROWED + SEED` with the tranche ledger
///             DECREMENTED instead of untouched;
///           * `_spamSlotToCapacity` is additionally now asserted to leave
///             `slotRegistryLength == 0`, which option (2) would NOT have
///             produced — that assertion is what distinguishes the option that
///             shipped from the one that did not.
///         `test_SCA_L11_control_healthySeedIsActiveAndFills` (which never
///         calls `_spamSlotToCapacity`) is UNCHANGED and still green — it is
///         the "the fix did not sever the honest path" bound.
///
///         The two cost/reachability tests were scoped to option (1) and moved
///         with it: every one of the five entrypoints now reverts
///         `NotLiquidator` for an arbitrary caller, and the gate fires BEFORE
///         the body's own precondition checks (a modifier runs first), which
///         is why `deposit` / `reelect` on a non-existent id revert
///         `NotLiquidator` rather than `UnknownProfile`.
///
/// @dev    REAL WIRING, NO MOCKS on the pieces that matter: real
///         `LqProfileRegistry` + real `LiqQueue` (+ `LiquidationEscrow`) + real
///         `Transmuter` + real `TranchePotAdapter`, wired exactly as
///         `script/DeployFullSystem.s.sol:1053-1078` wires them
///         (`initialize(tranchePotAdapter)`, `setLiquidator(liqQueue)`,
///         `setVirtualSeeder(transmuter)`, `transmuter.setLqRegistry`,
///         `transmuter.setLiquidationConsumer(liqQueue)`,
///         `liqQueue.setLqBackstop(registry, transmuter)`). The fixture shape
///         mirrors `test/Hp50SharedPrincipal.t.sol:73-140`; only the CDP /
///         collateral side is stubbed, which is upstream of everything asserted
///         here (the queue is driven directly from its wired `positionsContract`
///         exactly as `LiquidationEngine` drives it in production).
abstract contract N12LqProfileSeedEvictionBase is Test {
    LiqQueue internal q;
    LiquidationEscrow internal esc;
    Transmuter internal tr;
    LqProfileRegistry internal registry;
    TranchePotAdapter internal adapter;
    MembraneToken internal cdt;
    MembraneToken internal paired;
    MembraneToken internal wethTok;
    MembraneToken internal wbtcTok;
    MembraneToken internal atomTok;
    MockCollateralI internal collateral;

    address internal constant OWNER = address(0xA11CE);
    address internal constant GOV = address(0xB0B);
    address internal constant ENGINE = address(0xE11); // the queue's positionsContract
    address internal constant POS_OWNER = address(0x2222);

    address internal constant ALICE = address(0xA1); // transmuter depositor (the backstop)
    address internal constant BOB = address(0xB1); // transmuter depositor (pot ballast)
    address internal constant NAT = address(0xC1); // ordinary escrowed bidder
    address internal constant ATTACKER = address(0xBAD); // holds nothing, ever

    bytes32 internal constant WETH = bytes32("WETH");
    bytes32 internal constant WBTC = bytes32("WBTC");
    bytes32 internal constant ATOM = bytes32("ATOM");

    uint256 internal constant TIER = 1;
    uint256 internal constant SEED = 100e18; // the transmuter's aggregate election
    uint256 internal constant ESCROWED = 20e18; // an ordinary bid beside it
    uint256 internal constant FAKE = 1_000e18; // self-declared, costs nothing

    // =================================================================
    // Setup — mirrors script/DeployFullSystem.s.sol:1053-1078
    // =================================================================

    function setUp() public {
        vm.warp(1 days);
        cdt = new MembraneToken("CDT", "CDT", OWNER);
        paired = new MembraneToken("Paired", "PAIR", OWNER);
        wethTok = new MembraneToken("WETH", "WETH", OWNER);
        wbtcTok = new MembraneToken("WBTC", "WBTC", OWNER);
        atomTok = new MembraneToken("ATOM", "ATOM", OWNER);
        collateral = new MockCollateralI();

        Transmuter.TConfig memory cfg = Transmuter.TConfig({
            discounts_contract: address(0),
            cdp_contract: address(0xCDD),
            collateral_contract: address(collateral),
            acquisition_contract: address(0xACC),
            revenue_distributor: address(0xDDD),
            cdt_denom: bytes32("CDT"),
            paired_asset_denom: bytes32("USDC"),
            usage_fee: 1e16,
            affiliate_fee: 0,
            send_swap_fee: false,
            revenue_distributor_fee_percentage: 1e17,
            max_management_fee: 1e17,
            switching_period: 14 days,
            switching_execution_window: 2 days
        });
        tr = new Transmuter(OWNER, GOV, cfg, IERC20(address(cdt)), IERC20(address(paired)));
        registry = new LqProfileRegistry(OWNER, GOV);
        adapter = new TranchePotAdapter(address(cdt), address(tr));

        LiqQueue.Config memory qcfg = LiqQueue.Config({
            positionsContract: address(0),
            osmosisProxyContract: address(0),
            waitingPeriod: 1 days,
            bidAsset: IERC20(address(0)),
            minimumBid: 1_000,
            maximumWaitingBids: 4
        });
        esc = new LiquidationEscrow(IERC20(address(cdt)), address(this));
        q = new LiqQueue(OWNER, GOV, IERC20(address(cdt)), qcfg, address(esc));
        esc.setQueue(address(q));

        vm.startPrank(OWNER);
        q.initialize(ENGINE);
        registry.initialize(address(adapter)); // F1 external-pot mode
        registry.setLiquidator(address(q));
        registry.setVirtualSeeder(address(tr));
        tr.setLqRegistry(address(registry));
        tr.setLiquidationConsumer(address(q));
        q.setLqBackstop(address(registry), address(tr));

        cdt.grantRole(cdt.MINTER_ROLE(), OWNER);
        cdt.grantRole(cdt.BURNER_ROLE(), address(q));
        cdt.grantRole(cdt.BURNER_ROLE(), address(esc));
        cdt.grantRole(cdt.BURNER_ROLE(), address(tr));
        wethTok.grantRole(wethTok.MINTER_ROLE(), OWNER);
        wbtcTok.grantRole(wbtcTok.MINTER_ROLE(), OWNER);
        atomTok.grantRole(atomTok.MINTER_ROLE(), OWNER);

        q.addQueue(WETH, 3, 1_000_000e18, IERC20(address(wethTok)));
        q.addQueue(WBTC, 3, 1_000_000e18, IERC20(address(wbtcTok)));
        q.addQueue(ATOM, 3, 1_000_000e18, IERC20(address(atomTok)));

        cdt.mint(ALICE, 10_000e18);
        cdt.mint(BOB, 10_000e18);
        cdt.mint(NAT, 10_000e18);
        vm.stopPrank();
        // ATTACKER is funded with NOTHING on purpose.
    }

    // -----------------------------------------------------------------
    // Helpers
    // -----------------------------------------------------------------

    function _enter(address u, bytes32 asset, bool junior, uint256 amount) internal {
        bytes32[] memory a = new bytes32[](1);
        bool[] memory j = new bool[](1);
        uint256[] memory v = new uint256[](1);
        a[0] = asset;
        j[0] = junior;
        v[0] = amount;
        vm.startPrank(u);
        cdt.approve(address(tr), amount);
        tr.enterVault(u, amount, 0, a, j, v, bytes32(0));
        vm.stopPrank();
    }

    /// @dev Unelected tranche stake so the HP-51 `pot x 80%` ceiling is never
    ///      the binding constraint (that clamp has its own tests in
    ///      `test/Hp50SharedPrincipal.t.sol`); this file is about the SEED LEG.
    function _fatPot() internal {
        _enter(BOB, WBTC, false, 500e18);
    }

    /// @dev The PRODUCTION seed: Transmuter.toggleLqBid -> LiqQueue
    ///      .submitVirtualBid -> lqRegistry.legElect (onlyLiquidator) ->
    ///      _seedVirtual -> _placeSeedLeg. Returns the lazily-created aggregate
    ///      VIRT profile id (`_seedVirtual` takes `profileCount++`,
    ///      `contracts/LqProfileRegistry.sol:474`; there is no public
    ///      `seedIdPlus1` view, so it is captured here).
    function _productionSeed(uint256 amount) internal returns (uint256 seedId) {
        seedId = registry.profileCount();
        vm.prank(ALICE);
        tr.toggleLqBid(WETH, true, ATOM, TIER, amount);
    }

    /// @dev An ordinary escrowed bid on the SAME slot, so a liquidation still
    ///      has something to eat after the backstop is gone — it makes the loss
    ///      quantitative instead of "the walk did nothing".
    function _escrowedBid(uint256 amount) internal {
        vm.startPrank(NAT);
        cdt.approve(address(esc), amount);
        q.submitBid(ATOM, TIER, amount, address(0));
        vm.stopPrank();
    }

    /// @dev THE ATTACK, UNCHANGED — and now REFUSED. Same caller, same combos,
    ///      same self-declared principals as the PoC form; the only difference
    ///      is that `registerProfile` carries `onlyLiquidator`, so every one of
    ///      the `n` calls reverts `NotLiquidator` and NOTHING is written.
    ///
    ///      The combo dedupe keys on the WHOLE (assets, tiers) tuple, so each
    ///      call still pads a DISTINCT dummy leg to stay unique — the technique
    ///      from `test/Hp50SharedPrincipal.t.sol`. `assets` must be strictly
    ///      ascending; the dummies are small integers and `bytes32("ATOM")` is
    ///      left-aligned, so the dummy sorts first. Keeping the inputs valid
    ///      matters: a call that reverted on shape rather than on AUTH would
    ///      make this helper prove nothing, so the selector is asserted
    ///      exactly.
    function _spamSlotToCapacity(uint256 n) internal {
        bytes32[] memory assets = new bytes32[](2);
        uint256[] memory tiers = new uint256[](2);
        assets[1] = ATOM;
        tiers[0] = TIER;
        tiers[1] = TIER;
        uint256 lenBefore = registry.slotRegistryLength(ATOM, TIER);
        for (uint256 i = 0; i < n; ++i) {
            assets[0] = bytes32(uint256(0x1000 + i));
            vm.prank(ATTACKER);
            vm.expectRevert(LqProfileRegistry.NotLiquidator.selector);
            registry.registerProfile(assets, tiers, 0 /* PHY */, FAKE + i);
        }
        // The seat count did not move by so much as one. This is the assertion
        // that separates the option that shipped (the write never happens) from
        // option (2) (the write happens, the seed is merely protected).
        assertEq(
            registry.slotRegistryLength(ATOM, TIER), lenBefore, "REFUSED: not one fake profile reached slotRegistry"
        );
    }

    /// @dev `legActive[id][asset]` via the only public read of it.
    function _seedLegActive(uint256 seedId) internal view returns (bool active) {
        (,, active) = registry.getProfileLeg(seedId, 0);
    }

    /// @dev Drive the queue from its wired `positionsContract`, exactly as
    ///      `LiquidationEngine` STEP 4 does (collateral is pre-funded by the
    ///      engine's Step 3 in production — `LiqQueue.sol:1336-1364`).
    /// @dev [REMEDIATION C3 parity] Production never sends a caller-chosen
    ///      collateral amount uncapped: it sizes what it seizes off
    ///      `q.totalBidSupply(asset)` — `consumeCdt = min(maxAmount, supply)`
    ///      (`LiquidationEngine.sol:1792-1794`) — then converts to collateral
    ///      by price, or 1:1 when no distinct collateral/credit price is
    ///      available (`LiquidationEngine.sol:1799-1801`'s fallback branch,
    ///      which is what applies here — this LiqQueue-level fixture carries
    ///      no oracle/price context). A helper that instead sent a FIXED
    ///      amount larger than what the queue could actually consume made
    ///      `LiqQueue.sol:1425`'s `mulDiv(sentAmount, f.consume, wantTotal)`
    ///      hand the bidder collateral disproportionate to the CDT it paid.
    function _walk(uint256 maxAmount) internal returns (uint256 sold, uint256 received) {
        uint256 supply = q.totalBidSupply(ATOM);
        uint256 sentAmount = maxAmount < supply ? maxAmount : supply;
        vm.prank(OWNER);
        atomTok.mint(address(q), sentAmount);
        vm.prank(ENGINE);
        (sold, received) = q.liquidate(ATOM, maxAmount, sentAmount, POS_OWNER);
    }
}

/// @notice Cases 1 and 2 of the SCA-L11 sweep: the healthy control (a live
///         production seed fills as designed) followed by the eviction attack,
///         which the `registerProfile` gate now refuses outright.
contract N12LqProfileSeedEviction_ControlAndEvictionTest is N12LqProfileSeedEvictionBase {
    // =================================================================
    // 1. CONTROL — the honest path, untouched
    // =================================================================

    /// @notice THE HEALTHY CONTROL, carried all the way to a REAL fill. With no
    ///         attacker in the picture the transmuter's aggregate seed is active,
    ///         advertises its full depth through every read `LiqQueue.liquidate`
    ///         performs, and a liquidation actually DRAWS it: the walk consumes
    ///         `ESCROWED + SEED` and the CDT comes off ALICE's tranche ledger.
    ///         This is the bound the fix must not break.
    function test_SCA_L11_control_healthySeedIsActiveAndFills() public {
        _fatPot();
        _enter(ALICE, WETH, true, 2 * SEED); // headroom: the draw is not the binding edge
        uint256 seedId = _productionSeed(SEED);
        _escrowedBid(ESCROWED);

        assertTrue(_seedLegActive(seedId), "control: the seed leg is active");
        assertEq(registry.seedDepthOf(ATOM, TIER), SEED, "control: seedDepthOf is the full election");
        assertEq(registry.slotRegistryLength(ATOM, TIER), 1, "control: the seed is the slot's only entry");
        assertEq(q.virtualDepthAt(ATOM, TIER), SEED, "control: the queue believes the backstop");

        uint256 stakeBefore = tr.userStakeCdt(ALICE, WETH, true);
        (uint256 sold, uint256 received) = _walk(ESCROWED + SEED);

        assertApproxEqAbs(received, ESCROWED + SEED, 2, "control: the backstop paid its full share");
        // Full consumption in one slot (queue supply == maxAmount here), so
        // the pro-rata `mulDiv(sentAmount, f.consume, wantTotal)` split is
        // exact: the collateral handed out matches 1:1 what was consumed.
        assertApproxEqAbs(sold, ESCROWED + SEED, 2, "control: collateral sold matches the CDT actually consumed 1:1");
        assertLt(tr.userStakeCdt(ALICE, WETH, true), stakeBefore, "control: CDT really came off the tranche ledger");
    }

    // =================================================================
    // 2. THE DEFECT, CLOSED — the LIVE production seed survives the spam
    // =================================================================

    /// @notice SCA-L11, REGRESSION form — same subject as the PoC: can 32 free
    ///         `registerProfile` calls from an address that holds nothing take
    ///         the slot to `C` and displace the production seed? They no longer
    ///         reach `slotRegistry` at all: `onlyLiquidator` refuses each one,
    ///         the slot keeps its single seed entry, and every depth read
    ///         `LiqQueue` performs still reports the backstop.
    ///
    ///         The PoC's durability section inverts with it. `reelect` was the
    ///         documented un-pause that could not run because the slot was
    ///         full; now there is nothing paused to re-elect, and topping the
    ///         election up GROWS the live depth instead of leaving it at zero.
    function test_SCA_L11_gatedSurface_liveSeedSurvivesTheSpam_andKeepsItsDepth() public {
        _fatPot();
        _enter(ALICE, WETH, true, 2 * SEED);
        uint256 seedId = _productionSeed(SEED);

        // --- HEALTHY CONTROL, asserted before anything is touched. These four
        //     reads are precisely what `LiqQueue.liquidate` consults during a
        //     fill (`LiqQueue.sol:1386-1396, 2198-2204`).
        assertTrue(_seedLegActive(seedId), "before: seed leg active");
        assertEq(registry.seedDepthOf(ATOM, TIER), SEED, "before: seedDepthOf == the election");
        (uint256 vDepthBefore,) = registry.legDepthAt(ATOM, TIER, registry.potUsable(), registry.biddingEscrowTotalOf());
        assertEq(vDepthBefore, SEED, "before: legDepthAt reports the backstop");
        (uint256 vSupplyBefore,) = registry.legSupply(ATOM, 3, registry.potUsable(), registry.biddingEscrowTotalOf());
        assertEq(vSupplyBefore, SEED, "before: legSupply reports the backstop");
        assertEq(q.virtualDepthAt(ATOM, TIER), SEED, "before: the queue believes it");

        // --- THE ATTACK, ATTEMPTED IN FULL. 32 calls that used to fill the slot
        //     to C = 32 and displace `_smallest(reg)` — the seed, at
        //     SEED < FAKE. Each now reverts `NotLiquidator` and the helper
        //     asserts the seat count never moved.
        uint256 cap = registry.C();
        _spamSlotToCapacity(cap);
        assertEq(registry.slotRegistryLength(ATOM, TIER), 1, "the slot still holds ONLY the seed");

        // --- THE OUTCOME. Every read that collapsed to 0 in the PoC is intact.
        assertTrue(_seedLegActive(seedId), "AFTER: legActive[seed][ATOM] is still true");
        assertEq(registry.seedDepthOf(ATOM, TIER), SEED, "AFTER: _seedDepthOf still reports the election");
        (uint256 vDepthAfter,) = registry.legDepthAt(ATOM, TIER, registry.potUsable(), registry.biddingEscrowTotalOf());
        assertEq(vDepthAfter, SEED, "AFTER: legDepthAt - the number read during a fill - is unchanged");
        (uint256 vSupplyAfter,) = registry.legSupply(ATOM, 3, registry.potUsable(), registry.biddingEscrowTotalOf());
        assertEq(vSupplyAfter, SEED, "AFTER: legSupply still reports the backstop across the asset's tiers");
        assertEq(q.virtualDepthAt(ATOM, TIER), SEED, "AFTER: the queue still believes the backstop");
        assertEq(q.virtualBidSupply(ATOM), SEED, "AFTER: and at the premium the depositor elected");

        // The depositor's own bid record is untouched — and now it AGREES with
        // the shared seed ledger, which is what `_legDepth`'s `min` of the two
        // was silently hiding when the seed was knocked out.
        (, uint256 liveBid) = q.virtualBidOf(ATOM, TIER, ALICE, true, WETH);
        assertEq(liveBid, SEED, "the depositor's bid record matches the depth actually advertised");

        // --- DURABILITY, INVERTED. `reelect` was the documented un-pause that
        //     could not run while the slot was full. It is now itself gated, and
        //     there is nothing to un-pause: from the wired liquidator it refuses
        //     with `LegNotPaused`, not `NoRoom`.
        vm.prank(ATTACKER);
        vm.expectRevert(LqProfileRegistry.NotLiquidator.selector);
        registry.reelect(seedId, ATOM);
        vm.prank(ALICE);
        vm.expectRevert(LqProfileRegistry.NotLiquidator.selector);
        registry.reelect(seedId, ATOM);
        vm.prank(address(q));
        vm.expectRevert(LqProfileRegistry.LegNotPaused.selector);
        registry.reelect(seedId, ATOM);

        // --- And topping the election UP now GROWS the depth, because
        //     `_seedVirtual`'s idp != 0 branch patches `slotProfileTotal`
        //     `if (legActive[...])` — which is true.
        _enter(ALICE, WETH, true, 2 * SEED);
        vm.prank(ALICE);
        tr.toggleLqBid(WETH, true, ATOM, TIER, SEED);
        assertTrue(_seedLegActive(seedId), "the leg is still seated after a top-up");
        assertEq(registry.seedDepthOf(ATOM, TIER), 2 * SEED, "the top-up GREW the live seed depth");
        assertGt(q.virtualDepthAt(ATOM, TIER), SEED, "and the queue sees the larger backstop");
    }
}

/// @notice Cases 3 and 4 of the SCA-L11 sweep: the real liquidation-time
///         consequence, in both the "seed already live" and "slot pre-filled
///         first" orderings. Both orderings now end with the backstop intact.
contract N12LqProfileSeedEviction_ConsequenceTest is N12LqProfileSeedEvictionBase {
    // =================================================================
    // 3. THE CONSEQUENCE — a real liquidation KEEPS the backstop
    // =================================================================

    /// @notice The number that matters to us, now measured on the fixed tree.
    ///         Same fixture as the control, same liquidation, same collateral,
    ///         and the slot is still spammed first — the spam is simply
    ///         refused. `LiqQueue.liquidate` therefore gives the VIRT leg its
    ///         FULL pro-rata share (`LqProfileRegistry.legConsume` computes
    ///         `vPart` from `_legDepth`), the walk consumes the escrowed bid
    ///         AND the seed, and the transmuter's pot really is drawn.
    ///         Delta vs the PoC: `SEED` of liquidation capacity, recovered.
    function test_SCA_L11_gated_liquidationStillDrawsTheTransmuterBackstop() public {
        _fatPot();
        _enter(ALICE, WETH, true, 2 * SEED);
        _productionSeed(SEED);
        _escrowedBid(ESCROWED);
        assertEq(q.virtualDepthAt(ATOM, TIER), SEED, "healthy before the spam");

        _spamSlotToCapacity(registry.C());

        // The spam is REFUSED, so the depositor's VIRT leg is still seated and
        // still the only one in the book. This is the eviction assertion; it is
        // taken BEFORE the walk because the walk legitimately closes the leg.
        assertEq(registry.legBidCount(ATOM, TIER, false), 1, "the VIRT leg book still holds the depositor's bid");

        uint256 stakeBefore = tr.userStakeCdt(ALICE, WETH, true);
        uint256 potBefore = cdt.balanceOf(address(tr));

        // Ask for the SAME total the control test consumed in full. The seed
        // survived, so `q.totalBidSupply(ATOM)` is `ESCROWED + SEED` again and
        // `_walk` sends the whole amount — exactly as `LiquidationEngine`
        // would, since it sizes what it seizes off the queue's supply.
        (uint256 sold, uint256 received) = _walk(ESCROWED + SEED);

        assertApproxEqAbs(received, ESCROWED + SEED, 2, "the escrowed bid AND the backstop were consumed");
        assertApproxEqAbs(sold, ESCROWED + SEED, 2, "collateral sold matches the CDT actually consumed 1:1");
        assertLt(tr.userStakeCdt(ALICE, WETH, true), stakeBefore, "the transmuter backstop really was drawn");
        assertLt(cdt.balanceOf(address(tr)), potBefore, "and real CDT left the pot to honour it");

        // Nothing the attacker did is anywhere in the system: no profile was
        // created at all, so there is no fake cohort to be absent from the leg
        // book. The seed is the registry's ONLY profile.
        assertEq(registry.profileCount(), 1, "the registry's only profile is the production seed");
        // And AFTER the walk it is gone, because it was drawn to zero, not
        // evicted: `_fillLeg` shaves every bid in the slot pro-rata
        // (`contracts/LqProfileRegistry.sol:1673`) and `legCredit` pops a bid
        // the moment its amount reaches 0 (`:1752`). A fully consumed backstop
        // closing its own leg is the designed end state.
        assertEq(registry.legBidCount(ATOM, TIER, false), 0, "the depositor's bid closed because it was FILLED");
        assertEq(registry.legBidCount(ATOM, TIER, true), 0, "and the PHY leg book is untouched");
        assertEq(atomTok.balanceOf(ATTACKER), 0, "the attacker was paid no collateral");
        assertEq(cdt.balanceOf(ATTACKER), 0, "and no CDT");
    }

    // =================================================================
    // 4. THE OTHER DIRECTION — pre-fill the slot FIRST
    // =================================================================

    /// @notice Same subject as the PoC's ordering case: the attack did not need
    ///         to race a live seed — filling the slot to `C` FIRST made the
    ///         production seed born paused, because `_placeSeedLeg`'s full-slot
    ///         branch sets `legActive[id][asset] = false` when the seed cannot
    ///         out-size the smallest incumbent, and `toggleLqBid` succeeded and
    ///         emitted with nothing telling the depositor their bid was inert.
    ///
    ///         The pre-fill is now refused, so the slot is EMPTY when the seed
    ///         arrives and `_placeSeedLeg` takes its `reg.length < C` free
    ///         branch. This is the ordering that proves the fix is structural
    ///         rather than a race the attacker merely lost: with the five
    ///         entrypoints gated, `_placeSeedLeg` is the sole writer of
    ///         `slotRegistry` and the full-slot branch is unreachable.
    function test_SCA_L11_gated_preFillIsRefused_newSeedIsBornActive() public {
        _fatPot();
        _spamSlotToCapacity(registry.C());
        assertEq(registry.slotRegistryLength(ATOM, TIER), 0, "the slot could not be pre-filled at all");

        _enter(ALICE, WETH, true, SEED);
        uint256 seedId = _productionSeed(SEED);

        assertEq(registry.slotRegistryLength(ATOM, TIER), 1, "the seed took the free seat");
        assertTrue(_seedLegActive(seedId), "the seed leg was born ACTIVE");
        assertEq(registry.seedDepthOf(ATOM, TIER), SEED, "full depth from birth");
        assertEq(q.virtualDepthAt(ATOM, TIER), SEED, "the queue sees the backstop");
        (, uint256 liveBid) = q.virtualBidOf(ATOM, TIER, ALICE, true, WETH);
        assertEq(liveBid, SEED, "and the depositor's bid record agrees with it");

        // `reelect` is gated too, and there is nothing paused to re-elect.
        vm.prank(ALICE);
        vm.expectRevert(LqProfileRegistry.NotLiquidator.selector);
        registry.reelect(seedId, ATOM);
        vm.prank(address(q));
        vm.expectRevert(LqProfileRegistry.LegNotPaused.selector);
        registry.reelect(seedId, ATOM);
    }
}

/// @notice Cases 5 and 6 of the SCA-L11 sweep, inverted: the N10 cost bound
///         (the attack pulled no token, and now writes no state either) and
///         completeness across the whole five-function set the sweep named.
contract N12LqProfileSeedEviction_CostTest is N12LqProfileSeedEvictionBase {
    // =================================================================
    // 5. THE COST SIDE OF THE N10 LINE
    // =================================================================

    /// @notice Same subject as the PoC: what does the attack cost, and what does
    ///         it buy? It still costs only gas — the fix deliberately does NOT
    ///         make these functions pull a token, so the unfunded-ledger
    ///         property is unchanged and the caller gate is doing all the work.
    ///         What changed is what it BUYS: nothing. The attacker declares
    ///         32 x `FAKE` (> 32,000e18) of principal while holding ZERO CDT and
    ///         granting ZERO allowance, and every call reverts before it can
    ///         write a seat or a wei of declared depth.
    function test_SCA_L11_gatedSurface_theAttackNowReverts_andNothingIsWritten() public {
        assertEq(cdt.balanceOf(ATTACKER), 0, "attacker starts with nothing");
        assertEq(cdt.allowance(ATTACKER, address(registry)), 0, "and approves nothing");

        _spamSlotToCapacity(registry.C());

        assertEq(cdt.balanceOf(ATTACKER), 0, "attacker still holds nothing");
        assertEq(cdt.balanceOf(address(registry)), 0, "the registry holds no CDT either");
        assertEq(registry.slotRegistryLength(ATOM, TIER), 0, "and the slot is EMPTY - not one seat was taken");
        assertEq(registry.slotProfileTotalOf(ATOM, TIER), 0, "not one wei of declared, unfunded depth was written");
        assertEq(registry.profileCount(), 0, "no profile was created at all");
    }

    /// @notice Completeness on the set the sweep named: all five entrypoints,
    ///         including the three value-shaped ones (`deposit`, `seedNative`,
    ///         `fundPot`) and `reelect`, refuse the same nobody-address.
    ///
    ///         `deposit` and `reelect` are called on a profile id that does not
    ///         exist. That is deliberate: a modifier runs BEFORE the body, so
    ///         `NotLiquidator` rather than `UnknownProfile` is the proof that
    ///         the gate — not an incidental precondition — is what refused.
    function test_SCA_L11_gated_theOtherEntrypointsAreClosedToo() public {
        _fatPot(); // so the external pot ceiling below is a NON-ZERO number

        bytes32[] memory assets = new bytes32[](1);
        uint256[] memory tiers = new uint256[](1);
        assets[0] = ATOM;
        tiers[0] = TIER;

        vm.prank(ATTACKER);
        vm.expectRevert(LqProfileRegistry.NotLiquidator.selector);
        registry.registerProfile(assets, tiers, 0, FAKE);

        vm.prank(ATTACKER);
        vm.expectRevert(LqProfileRegistry.NotLiquidator.selector);
        registry.deposit(0, FAKE); // gate precedes the UnknownProfile check

        vm.prank(ATTACKER);
        vm.expectRevert(LqProfileRegistry.NotLiquidator.selector);
        registry.seedNative(ATOM, TIER, FAKE);

        vm.prank(ATTACKER);
        vm.expectRevert(LqProfileRegistry.NotLiquidator.selector);
        registry.fundPot(FAKE);

        vm.prank(ATTACKER);
        vm.expectRevert(LqProfileRegistry.NotLiquidator.selector);
        registry.reelect(0, ATOM); // gate precedes the UnknownProfile check

        assertEq(cdt.balanceOf(ATTACKER), 0, "not one wei was pulled by any of them");
        assertEq(registry.profileCount(), 0, "registerProfile wrote no profile");
        assertEq(registry.nativeTotalOf(ATOM, TIER), 0, "seedNative wrote NO unfunded native depth");
        assertEq(registry.pot(), 0, "fundPot wrote NO unfunded internal pot");
        assertEq(registry.physIn(), 0, "and the physical in-flow ledger never moved");

        // The internal pot is inert in production either way:
        // `initialize(tranchePotAdapter)` put the registry in F1 EXTERNAL-pot
        // mode, so `_potUsable` reads the adapter, not `pot`. The PoC form of
        // this test proved that a FAKE internal pot could not inflate the fill
        // ceiling; the stronger statement now available is that no fake
        // internal pot can exist at all, while the ceiling is still the real
        // transmuter pot.
        assertEq(
            registry.potUsable(),
            (adapter.usableCdt() * registry.USABLE_NUM()) / registry.USABLE_DEN(),
            "external-pot mode: the ceiling is the REAL transmuter pot"
        );
        assertGt(registry.potUsable(), 0, "and it is a live, non-zero number - not a vacuous 0 == 0");
    }
}
