// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {Cdp} from "../../contracts/Cdp.sol";
import {CdpInternal} from "../../contracts/lib/CdpInternal.sol";
import {Collateral} from "../../contracts/Collateral.sol";
import {Debt} from "../../contracts/Debt.sol";
import {SystemDiscounts} from "../../contracts/SystemDiscounts.sol";
import {MembraneToken} from "../../contracts/lib/Tokenfactory.sol";
import {PositionCustody, IPositionCustody} from "../../contracts/lib/PositionCustody.sol";
import {Auction} from "../../contracts/Auction.sol";
import {MockFiatToken} from "../mocks/MockFiatToken.sol";

// Cross-organ mocks are REUSED from the USDC blacklist suite (owner of that
// file is a concurrent fixture-repair task; names/signatures are fixed there,
// and this file must never edit it).
import {
    BL_Reserve,
    BL_Disco,
    BL_Junior,
    BL_Senior,
    BL_Engine,
    BL_DiscoStub,
    BL_Oracle
} from "../UsdcBlacklistAuction.t.sol";

/// @title  SCA-L6 — the issuer-freeze auction has no solvency precondition
/// @notice change-control N12 (owner ruling 2026-09-17): a split-off entry
///         point inherits the authorization of whoever could reach it before
///         the split. `startBlacklistAuction` is the REVERSE shape of the
///         `LiquidationEngine.liquidate` case pinned in
///         `N12EngineCallerGate.t.sol`: the permissionless entry came FIRST
///         (`Auction.sol:1021`, commit `ccd0d243`) and the gated caller —
///         `Cdp.liquidate` STEP 7's auto-handoff (`Cdp.sol:2203-2233`,
///         `74b0c183`) — was wrapped around it LATER. The gate never
///         propagated, so the auction pipeline can be entered on a position
///         the CDP itself refuses to liquidate.
///
///         WHAT THIS FILE IS. The sweep
///         (`docs/SPLIT-CONTRACT-AUTHORIZATION-SWEEP-2026-09-17.md` §1, SCA-L6)
///         recorded this by CODE TRACE ONLY. Per change-control N10 an
///         un-driven finding is unproven, so this file drives it end to end
///         and puts numbers on the gap. It is a DOCUMENTING regression: every
///         assertion here describes the tree AS IT IS TODAY. No fix is
///         proposed or applied — the behaviour change needs owner sign-off,
///         and the owner rulings that exist (2026-08-25, 2026-08-27,
///         `specs/FROZEN_COLLATERAL.md:136-138,213-216`) all assume the freeze
///         CAUSES insolvency. None of them covers a position whose frozen
///         asset the protocol does not need.
///
///         THE ASYMMETRY, in one line per door:
///           Cdp.liquidate(pid, owner)          | Auction.startBlacklistAuction(pid)
///           post-unfreeze grace  :2005         | -
///           insolvent(frozen @ 0):2042         | -              <-- missing
///           per-asset price-safe :2062         | -
///                                              | extraction wired / no live
///                                              | auction / isPositionCollateralFrozen
///
///         LIVE EXPOSURE WAS LOW WHEN THIS WAS WRITTEN, on the reasoning that
///         `DeployFullSystem` registered no custodied denom, so no clone was
///         ever minted and every lot quoted 0 — this fixture registered two
///         explicitly to reach "the state one `setCustodiedDenom` call away".
///         THAT PREMISE IS DEAD as of the 2026-09-18 default-on ruling: custody
///         needs no registration, `isCustodiedDenom` is derived from the
///         `assetToken` wire, and the shipped deploy therefore lands in exactly
///         the state this fixture models. The scenario is LIVE, not pre-emptive,
///         and the hardening it pins is load-bearing at launch.
///
///         AUCTION CONFIG IS THE DEPLOYED ONE (`DeployFullSystem.s.sol:403-410`):
///         `initialDiscount = 1%`, `discountIncrease = 1%` per 36 s, and
///         `desiredAsset == mbrnDenom` so the delay window is skipped
///         (`Auction.sol:1356`). The 99% `DISCOUNT_CAP` (`Auction.sol:150`) is
///         therefore reached at tick 98 = 3,528 s ≈ 58.8 min, inside the 7-day
///         `blacklistAuctionDuration` (`Auction.sol:298`). The floor price is
///         1% of face; the numbers logged below are the no-competition worst
///         case, which is the bound that matters for a lot nobody else wants.
abstract contract N12BlacklistAuctionSolventBase is Test {
    Cdp internal cdp;
    Collateral internal collateral;
    Debt internal debt;
    SystemDiscounts internal sysd;
    Auction internal auction;
    BL_Oracle internal oracle;
    BL_Disco internal disco;
    BL_Engine internal mEngine;

    MembraneToken internal cdt;
    MembraneToken internal atomToken;
    MockFiatToken internal usdc; // custodied + freezable (Circle ABI)
    MockFiatToken internal usdt; // custodied, NEVER frozen — the amplifier
    PositionCustody internal custodyImpl;

    address internal constant OWNER = address(0xA11CE);
    address internal constant GOV = address(0xB0B);
    address internal constant ALICE = address(0x1111);
    address internal constant BUYER = address(0x3333);
    address internal constant TREASURY = address(0x7777);
    /// @dev Unprivileged third party. Never the position owner, never wired to
    ///      any role, holds no CDT — the "arbitrary caller" of the sweep.
    address internal constant ATTACKER = address(0xBAD);

    bytes32 internal constant ATOM = bytes32("ATOM");
    bytes32 internal constant USDC = bytes32("USDC");
    bytes32 internal constant USDT = bytes32("USDT");
    bytes32 internal constant MBRN = bytes32("MBRN");
    bytes32 internal constant CDT_DENOM = bytes32("CDT");

    /// @dev `initialDiscount(1%) + 1% * ticks >= DISCOUNT_CAP(99%)` first holds
    ///      at `ticks == 98`; `ticks = elapsed / 36`. Auction.sol:1365-1368.
    uint256 internal constant SECONDS_TO_FLOOR = 98 * 36; // 3_528

    function setUp() public {
        // Genesis collateral: ATOM (70% LTV, pooled) + two custodied dollar
        // denoms at 90% LTV. Both custodied denoms share ONE clone per
        // position (`Cdp._reconcileCustody`, Cdp.sol:3437-3467).
        Collateral.AssetParams[] memory genesis = new Collateral.AssetParams[](3);
        genesis[0].denom = ATOM;
        genesis[0].temp_ltv = 7e17;
        genesis[0].max_threshold_to_delay = 95e16;
        genesis[0].oracle_source = address(0xFEED);
        genesis[0].enabled = true;
        genesis[1].denom = USDC;
        genesis[1].temp_ltv = 9e17;
        genesis[1].max_threshold_to_delay = 97e16;
        genesis[1].oracle_source = address(0xFEED);
        genesis[1].enabled = true;
        genesis[2].denom = USDT;
        genesis[2].temp_ltv = 9e17;
        genesis[2].max_threshold_to_delay = 97e16;
        genesis[2].oracle_source = address(0xFEED);
        genesis[2].enabled = true;

        collateral = new Collateral(OWNER, GOV, genesis);
        BL_DiscoStub discoStub = new BL_DiscoStub();
        discoStub.setLtv(ATOM, 7e17);
        discoStub.setLtv(USDC, 9e17);
        discoStub.setLtv(USDT, 9e17);
        vm.prank(OWNER);
        collateral.initialize(address(discoStub), address(0xD15C0));

        cdt = new MembraneToken("Membrane CDT", "CDT", OWNER);
        atomToken = new MembraneToken("ATOM", "ATOM", OWNER);
        usdc = new MockFiatToken("USD Coin", "USDC");
        usdt = new MockFiatToken("Tether USD", "USDT");
        custodyImpl = new PositionCustody();

        sysd = new SystemDiscounts(OWNER, GOV);
        oracle = new BL_Oracle();
        oracle.setPrice(ATOM, 1e18);
        oracle.setPrice(USDC, 1e18);
        oracle.setPrice(USDT, 1e18);

        Debt.Basket memory seeded = Debt.Basket({
            cdt_minted: 1_000_000e18,
            pending_revenue: 0,
            debt_cap: 10_000_000e18,
            base_interest_rate: 5e16,
            last_accrued: uint64(block.timestamp),
            circuit_breaker: false,
            distribute_revenue: true
        });
        address predictedCdp = vm.computeCreateAddress(address(this), vm.getNonce(address(this)) + 1);
        debt = new Debt(OWNER, GOV, predictedCdp, IERC20(address(cdt)), seeded, 1e17);

        Cdp.ConstructorParams memory cp;
        cp.owner = OWNER;
        cp.governance = GOV;
        cp.collateral = address(collateral);
        cp.debtContract = address(debt);
        cp.systemDiscounts = address(sysd);
        cp.oracle = address(oracle);
        cp.liqFee = 5e16;
        cp.affiliateFeeMax = 5e16;
        cp.debtMinimum = 1;
        cp.liquidationStatLimit = 100;
        cp.baseInterestRate = 5e16;
        cp.maxAdaptiveRate = 1e18;
        cdp = new Cdp(cp);
        require(address(cdp) == predictedCdp, "cdp prediction");

        // PRODUCTION auction config (script/DeployFullSystem.s.sol:403-410) so
        // the decay numbers this file logs are the shipped ones, not a
        // fixture-flavoured variant. `desiredAsset == mbrnDenom` ⇒ delay 0.
        Auction.Config memory cfg = Auction.Config({
            mbrnDenom: MBRN,
            cdtDenom: CDT_DENOM,
            desiredAsset: MBRN,
            positionsContract: address(cdp),
            stakingContract: address(0x2),
            twapTimeframeM: 60,
            initialDiscount: 1e16, // 1%
            discountIncreaseTimeframeS: 36,
            discountIncrease: 1e16, // 1% per 36s
            sendToStakers: false,
            delayWindowM: 60
        });
        auction = new Auction(OWNER, GOV, IERC20(address(cdt)), cfg);

        vm.startPrank(OWNER);
        cdt.grantRole(cdt.MINTER_ROLE(), address(debt));
        cdt.grantRole(cdt.MINTER_ROLE(), OWNER);
        cdt.grantRole(cdt.BURNER_ROLE(), address(cdp));
        atomToken.grantRole(atomToken.MINTER_ROLE(), OWNER);
        debt.initialize(address(0), address(0xDEADBEEF));
        vm.stopPrank();

        BL_Reserve mReserve = new BL_Reserve();
        disco = new BL_Disco();
        BL_Junior mJunior = new BL_Junior();
        BL_Senior mSenior = new BL_Senior();
        mEngine = new BL_Engine();

        vm.startPrank(OWNER);
        cdp.initialize(
            address(auction),
            address(mEngine),
            address(disco),
            address(oracle),
            address(mReserve),
            address(mJunior),
            address(mSenior)
        );
        cdp.registerSupplyCap(ATOM, 10_000_000e18);
        cdp.registerSupplyCap(USDC, 10_000_000e18);
        cdp.registerSupplyCap(USDT, 10_000_000e18);
        cdp.setAssetToken(ATOM, address(atomToken));
        cdp.setAssetToken(USDC, address(usdc));
        cdp.setAssetToken(USDT, address(usdt));
        cdp.setUsdcCustodyImpl(address(custodyImpl));
        // NO REGISTRATION CALL EXISTS ANY MORE. Custody is DEFAULT-ON (owner
        // ruling 2026-09-18), so the ATOM/USDC/USDT wires above are what make
        // all three custodied — and the shipped deploy no longer "omits" a
        // call, which is what this fixture used to have to compensate for.
        cdp.setProtocolTreasury(TREASURY);
        vm.stopPrank();

        vm.prank(OWNER);
        auction.setCdpBlacklistExtraction(address(cdp));

        vm.startPrank(OWNER);
        atomToken.mint(ALICE, 1_000_000e18);
        cdt.mint(BUYER, 1_000_000e18);
        vm.stopPrank();
        usdc.mint(ALICE, 1_000_000e18);
        usdt.mint(ALICE, 1_000_000e18);

        vm.startPrank(ALICE);
        atomToken.approve(address(cdp), type(uint256).max);
        cdt.approve(address(cdp), type(uint256).max);
        vm.stopPrank();
        vm.prank(BUYER);
        cdt.approve(address(auction), type(uint256).max);
    }

    // ---------------------------------------------------------------
    // helpers
    // ---------------------------------------------------------------

    function _funds(bytes32 d, uint256 a) internal pure returns (CdpInternal.Fund[] memory f) {
        f = new CdpInternal.Fund[](1);
        f[0] = CdpInternal.Fund({denom: d, amount: a});
    }

    /// @notice A position holding ATOM (seizable, never frozen) plus USDC that
    ///         the issuer then freezes. ATOM alone covers the debt many times
    ///         over, so the protocol is not at risk.
    /// @dev    ATOM USED TO BE POOLED here; under default-on custody (2026-09-18)
    ///         it is custodied like everything else and shares the position's
    ///         clone. It is still the SEIZABLE, never-frozen leg — that is what
    ///         the fixture needs it for — but "non-custodied" is no longer a
    ///         true description of it anywhere in this file.
    ///         Both deposits approve the CDP, which is now the only address a
    ///         depositor ever approves (owner ruling 2026-09-19).
    function _openSolventMixed(uint256 atomAmt, uint256 usdcAmt, uint256 debtAmt)
        internal
        returns (uint256 pid, address clone)
    {
        vm.startPrank(ALICE);
        pid = cdp.deposit(0, ALICE, _funds(ATOM, atomAmt));
        usdc.approve(address(cdp), type(uint256).max);
        cdp.deposit(pid, ALICE, _funds(USDC, usdcAmt));
        clone = cdp.usdcCustodyOf(pid);
        if (debtAmt > 0) cdp.increaseDebt(pid, ATOM, debtAmt);
        vm.stopPrank();
        // The issuer freezes THIS position's clone only.
        usdc.blacklist(clone);
    }

    /// @notice Assert the honest door is shut: the CDP refuses to liquidate
    ///         this position because, with the frozen entry valued at 0, the
    ///         remaining collateral still covers the debt (`Cdp.sol:2042-2058`).
    ///         Every test below opens with this control.
    function _assertProtocolNotAtRisk(uint256 pid) internal {
        vm.prank(ATTACKER);
        vm.expectRevert(Cdp.InsolventAfterAction.selector);
        cdp.liquidate(pid, ALICE);
        assertFalse(mEngine.liquidateCalled(), "control: the engine was never reached");
    }
}

/// @notice Cases 1 and 2 of the SCA-L6 sweep: the auction lot is priced and
///         settled on a SOLVENT mixed position, first for the frozen entry
///         alone and then for the amplified (frozen + unfrozen) lot.
contract N12BlacklistAuctionSolvent_MixedPositionTest is N12BlacklistAuctionSolventBase {
    // ===============================================================
    // 1 — SOLVENT MIXED POSITION
    // ===============================================================

    /// @notice PINS (present behaviour): a position the CDP refuses to
    ///         liquidate can still be walked into the freeze-auction pipeline
    ///         by an address with no role, and its custodied collateral sold
    ///         out from under it at the 1%-of-face Dutch floor.
    ///
    /// @dev    WHICH ASSERTION FLIPS AFTER A FIX. If option (1) of the sweep
    ///         lands — `startBlacklistAuction` requires
    ///         `insolvent(frozen @ 0)`, mirroring `Cdp.sol:2042` — then the
    ///         `vm.prank(ATTACKER); auction.startBlacklistAuction(pid)` below
    ///         must REVERT and everything after it (the price assertions, the
    ///         settle, the collateral removal) becomes unreachable; this test
    ///         is then rewritten as an `expectRevert` on that one call, with
    ///         the `_assertProtocolNotAtRisk` control kept verbatim in front.
    ///         Option (2) — restrict the lot to FROZEN entries — SHIPPED
    ///         2026-09-19. It does not flip the face value here (USDC is the
    ///         only FROZEN entry, so the narrow lot and the old lot agree at
    ///         100e18), but it does flip what happens to ATOM: under default-on
    ///         custody ATOM is custodied too and shared the same clone, so it
    ///         is now EVACUATED back into the CDP's pool instead of travelling
    ///         to the buyer. Without option (2) this test's own `face == 100e18`
    ///         assertion would have failed under default-on, reading 1,100e18.
    ///         The real flip is in test 2. Option (3) — rule it intended — was
    ///         not taken.
    ///
    /// @dev    SELF-SETTLE ESCAPE. `Auction.settleBlacklistAuction` carries no
    ///         guard against the POSITION OWNER settling their own lot
    ///         (`Auction.sol:1151`), and excess proceeds are refunded to
    ///         `sendExcessTo == p.owner` (`Cdp.sol:4008`). So an attentive
    ///         borrower holding ~face-value CDT can settle their own auction
    ///         instead of letting a stranger do it, capping their loss at
    ///         whatever discount has accrued so far (~1% at t0, growing
    ///         1%/36s toward the 99% floor) — NOT the ~99e18 this test's
    ///         "[1] borrower value lost" log measures below, which is the
    ///         INATTENTIVE-BORROWER / UNOPPOSED-FLOOR-BUYER bound, not the
    ///         borrower's unavoidable loss. What stays real regardless of
    ///         self-settle: the griefer pays only gas (one
    ///         `startBlacklistAuction` call) to force an adversarially-timed
    ///         liquidity demand on a SOLVENT borrower, who must now find ~99%
    ///         of face in CDT and settle immediately, or wait for a cheaper
    ///         price and risk a third party (like `BUYER` below) taking the
    ///         lot first.
    function test_SCAL6_solventMixedPosition_permissionlessAuctionSellsHealthyCollateral() public {
        // N10 direction: the adversary wants the BORROWER's custodied
        // collateral to move OUT of the position at the lowest price the
        // curve allows; it costs them one `startBlacklistAuction` call (no
        // capital, no role) plus, if they also want the lot, 1% of its oracle
        // face value in CDT after waiting ~59 minutes.
        (uint256 pid, address clone) = _openSolventMixed(1_000e18, 100e18, 100e18);

        // --- control: the protocol is NOT at risk -------------------------
        _assertProtocolNotAtRisk(pid);

        uint256 collateralValueBefore = cdp.positionCollateralValue(pid);
        uint256 debtBefore = cdp.positionDebt(pid);
        (,,,, uint256 clenBefore,) = cdp.position(pid);
        assertEq(clenBefore, 2, "fixture: ATOM + custodied USDC");

        // --- the unguarded door -------------------------------------------
        assertTrue(cdp.isPositionCollateralFrozen(pid), "the only gate the auction carries");
        vm.prank(ATTACKER);
        auction.startBlacklistAuction(pid); // no solvency precondition (Auction.sol:1021-1024)

        (, uint256 face, address excessTo,) = cdp.quoteFrozenAuction(pid);
        assertEq(
            face,
            100e18,
            "lot = this position's one FROZEN custodied entry at oracle value; test 2 proves the unfrozen ones are excluded"
        );
        assertEq(excessTo, ALICE, "sendExcessTo is the position owner, not the caller");
        assertEq(auction.blacklistAuctionPrice(pid), 99e18, "t0: 1% opening discount");

        // --- decay to the floor, inside the 7-day window -------------------
        // TIMESTAMP TRAP (memory: foundry-warp-cse-stale-timestamp): exactly
        // ONE `skip` per test body — via_ir folds `block.timestamp` across a
        // second warp and it silently no-ops.
        skip(SECONDS_TO_FLOOR);
        assertLt(
            SECONDS_TO_FLOOR, uint256(auction.blacklistAuctionDuration()), "floor is reached well inside the window"
        );
        uint256 floorPrice = auction.blacklistAuctionPrice(pid);
        assertEq(floorPrice, 1e18, "DISCOUNT_CAP 99% => floor is 1% of face (Auction.sol:150,1367)");

        // --- PRE-SETTLE: where the healthy ATOM actually is ----------------
        // Without this pair, the post-settlement balance assertions below
        // would pass IDENTICALLY if the promote branch had regressed and the
        // ATOM had never left the shared pool in the first place — a pool
        // balance of 1_000e18 "after evacuation" proves nothing unless the
        // pool was empty before it. Idiom copied from
        // `test_FrozenOnlyLot_HealthyCustodiedEntryStaysWithThePosition`
        // (`test/UsdcBlacklistAuction.t.sol`).
        assertEq(atomToken.balanceOf(clone), 1_000e18, "PRE-SETTLE: the ATOM is inside the clone");
        assertEq(atomToken.balanceOf(address(cdp)), 0, "PRE-SETTLE: and none of it is in the shared pool");

        // --- an unrelated buyer takes the lot ------------------------------
        vm.prank(BUYER);
        auction.settleBlacklistAuction(pid, type(uint256).max);

        uint256 debtAfter = cdp.positionDebt(pid);
        (,,,, uint256 clenAfter,) = cdp.position(pid);

        assertEq(clenAfter, 1, "the FROZEN custodied entry was removed from a SOLVENT position");
        (bytes32[] memory assetsAfter,,,,,,,,) = cdp.positionCollateral(pid, ALICE);
        // ATOM is custodied too under default-on, so it lived in the same clone
        // and was EVACUATED back into the pool rather than sold with it.
        assertEq(assetsAfter[0], ATOM, "the unfrozen entry survives on the position");
        assertEq(atomToken.balanceOf(address(cdp)), 1_000e18, "...with its tokens evacuated to the pool");
        assertEq(atomToken.balanceOf(clone), 0, "...and none of it left in the sold container");
        assertEq(cdp.usdcCustodyOf(pid), address(0), "clone detached from the position");
        assertEq(IPositionCustody(clone).owner(), BUYER, "clone (and its 100 USDC) now belongs to the buyer");
        assertEq(usdc.balanceOf(clone), 100e18, "the tokens themselves never moved - only ownership");
        assertGt(debtBefore, debtAfter, "proceeds retired some debt");
        assertGt(debtAfter, 0, "...but the position is still open and still indebted");

        // --- the size of the gap, in numbers ------------------------------
        emit log_named_uint("[1] collateral value BEFORE (CDT)", collateralValueBefore);
        emit log_named_uint("[1] collateral value AFTER  (CDT)", cdp.positionCollateralValue(pid));
        emit log_named_uint("[1] lot face value          (CDT)", face);
        emit log_named_uint("[1] price paid at the floor (CDT)", floorPrice);
        emit log_named_uint("[1] debt BEFORE             (CDT)", debtBefore);
        emit log_named_uint("[1] debt AFTER              (CDT)", debtAfter);
        // INATTENTIVE-BORROWER / UNOPPOSED-FLOOR-BUYER bound, not an
        // unavoidable loss — see the `@dev SELF-SETTLE ESCAPE` note above.
        emit log_named_uint("[1] borrower value lost, inattentive-borrower bound (CDT)", face - floorPrice);
        emit log_named_uint("[1] face / floor ratio            ", face / floorPrice);
        emit log_named_uint("[1] seconds start -> floor        ", SECONDS_TO_FLOOR);
    }

    // ===============================================================
    // 2 — THE AMPLIFIER, CLOSED: the lot is the FROZEN ENTRIES ONLY
    // ===============================================================

    /// @notice PINS THE FIX. This test used to pin the DEFECT — that the
    ///         auction lot was priced over EVERY custodied entry, frozen or
    ///         not, and that settlement removed them all, so one frozen
    ///         dollar-denom dragged a second, perfectly transferable custodied
    ///         denom out of the position with it. Option (2) of the sweep
    ///         landed (owner ruling 2026-09-19), so every one of those
    ///         assertions is now INVERTED and this test pins the narrow lot.
    ///
    /// @dev    THE FLIP THE ORIGINAL NATSPEC PREDICTED, LINE FOR LINE. It said:
    ///         "`assertEq(face, 350e18)` becomes `assertEq(face, 100e18)`, and
    ///         `assertEq(clenAfter, 1)` becomes `assertEq(clenAfter, 2)` with
    ///         the surviving entries ATOM + USDT. `Cdp.quoteFrozenAuction` and
    ///         `Cdp._removeUsdcCollateral` must then change together — they are
    ///         the pricing side and the delivery side of the same lot, and
    ///         splitting them would price a lot the settlement does not
    ///         deliver." That is exactly what shipped:
    ///         {Cdp.quoteFrozenAuction} now skips any entry for which
    ///         `_isFrozenFor` is false, and
    ///         {Cdp._removeFrozenCustodiedCollateral} (the renamed
    ///         `_removeUsdcCollateral`) removes the same set — plus a third
    ///         leg the original prediction did not name, because it only
    ///         becomes necessary once custody is default-ON: the healthy
    ///         balances must be EVACUATED out of the clone before `detach`,
    ///         or they would still travel with the container even after being
    ///         priced out of the lot. So `usdt.balanceOf(clone) == 250e18`
    ///         ("travelled with the clone") inverts to zero, with the tokens
    ///         back in the CDP's shared pool.
    ///
    ///         DEFAULT-ON WIDENED THE ORIGINAL DEFECT BEFORE IT CLOSED IT.
    ///         When this test was written only USDC and USDT were registered
    ///         custodied, so the whole-clone lot was 350. Under default-on
    ///         ATOM is custodied too and sits in the same clone, so the
    ///         un-fixed lot would have been 1,350 — the position's ENTIRE
    ///         basket, on a permissionless 99%-off block, triggered by one
    ///         Circle blacklisting. That is why the fix is a REQUIRED
    ///         companion to default-on and not an independent improvement.
    function test_SCAL6_amplifierClosed_lotExcludesTheNonFrozenCustodiedDenom() public {
        // N10 direction: the adversary still wants MORE of the borrower's
        // collateral inside the lot than the freeze actually touched. The lot
        // definition is now what denies it — amplification is no longer free,
        // it is impossible.
        vm.startPrank(ALICE);
        uint256 pid = cdp.deposit(0, ALICE, _funds(ATOM, 1_000e18));
        usdc.approve(address(cdp), type(uint256).max);
        cdp.deposit(pid, ALICE, _funds(USDC, 100e18));
        // NOTE: under default-on custody the clone is minted on the ATOM
        // deposit above, not here — ATOM is custodied too.
        address clone = cdp.usdcCustodyOf(pid);
        // A second custodied denom lands in the SAME clone. THE ALLOWANCE IS
        // OWED TO THE CDP, not to the clone (owner ruling 2026-09-19): deposits
        // always pull to the CDP and are moved into the clone internally.
        usdt.approve(address(cdp), type(uint256).max);
        cdp.deposit(pid, ALICE, _funds(USDT, 250e18));
        cdp.increaseDebt(pid, ATOM, 100e18);
        vm.stopPrank();

        // ONLY USDC is frozen; USDT is left untouched. Note: this does not
        // pin a "real per-asset distinction" against an unknown-ABI silence —
        // `AssetFreezeList`'s probe (`contracts/lib/AssetFreezeList.sol:24-31,
        // 40-44`) deliberately treats "asset doesn't implement the
        // freeze-list ABI" and "asset implements it and answers false"
        // identically: both read as NOT frozen. This test only pins that
        // USDC reads frozen and USDT does not.
        usdc.blacklist(clone);
        assertTrue(cdp.isCloneBlacklisted(pid, USDC), "USDC entry frozen");
        assertFalse(cdp.isCloneBlacklisted(pid, USDT), "USDT entry NOT frozen - freely transferable");

        // --- control: the protocol is NOT at risk -------------------------
        _assertProtocolNotAtRisk(pid);

        vm.prank(ATTACKER);
        auction.startBlacklistAuction(pid);

        (, uint256 face,,) = cdp.quoteFrozenAuction(pid);
        (,, uint256 recordedFace,,,,, bool live) = auction.blacklistAuctions(pid);
        assertTrue(live, "auction opened on a solvent position");
        assertEq(recordedFace, face, "the record snapshots the same face value");
        // INVERTED (was 350e18, and would be 1350e18 under default-on custody
        // with the old whole-clone lot): the lot is the frozen entry, alone.
        assertEq(face, 100e18, "NO AMPLIFIER: the lot is the 100 frozen USDC and nothing else");

        skip(SECONDS_TO_FLOOR);
        uint256 floorPrice = auction.blacklistAuctionPrice(pid);
        // INVERTED (was 3.5e18 = 1% of the amplified face).
        assertEq(floorPrice, 1e18, "floor is 1% of the FROZEN-ONLY face");

        // PRE-SETTLE: both healthy balances are INSIDE the clone and NONE of
        // either is in the shared pool. Without this, the post-settlement
        // "...it was evacuated into the CDP pool" assertions below pass
        // identically in a tree where the promote regressed and the tokens
        // never left the pool at all. Idiom copied from
        // `test_FrozenOnlyLot_HealthyCustodiedEntryStaysWithThePosition`
        // (`test/UsdcBlacklistAuction.t.sol`).
        assertEq(usdt.balanceOf(clone), 250e18, "PRE-SETTLE: the USDT is inside the clone");
        assertEq(usdt.balanceOf(address(cdp)), 0, "PRE-SETTLE: and none of it is pooled");
        assertEq(atomToken.balanceOf(clone), 1_000e18, "PRE-SETTLE: the ATOM is inside the clone");
        assertEq(atomToken.balanceOf(address(cdp)), 0, "PRE-SETTLE: and none of it is pooled");

        vm.prank(BUYER);
        auction.settleBlacklistAuction(pid, type(uint256).max);

        (,,,, uint256 clenAfter,) = cdp.position(pid);
        // INVERTED (was 1): only the frozen USDC entry is removed.
        assertEq(clenAfter, 2, "ONLY the frozen entry was removed - ATOM and USDT survive");
        (bytes32[] memory assetsAfter,,,,,,,,) = cdp.positionCollateral(pid, ALICE);
        // `_removeFrozenCustodiedCollateral` splices swap-with-last, so the
        // USDT entry lands in the hole USDC left at index 1.
        assertEq(assetsAfter[0], ATOM, "ATOM survives on the position");
        assertEq(assetsAfter[1], USDT, "so does the unfrozen custodied USDT");
        // INVERTED (was `usdt.balanceOf(clone) == 250e18`, "travelled with the
        // clone"): the healthy balances are evacuated back into the CDP's
        // shared pool before the container changes hands.
        assertEq(usdt.balanceOf(clone), 0, "the unfrozen USDT did NOT travel with the clone");
        assertEq(usdt.balanceOf(address(cdp)), 250e18, "...it was evacuated into the CDP pool");
        assertEq(atomToken.balanceOf(clone), 0, "the unfrozen ATOM did not travel either");
        assertEq(atomToken.balanceOf(address(cdp)), 1_000e18, "...also evacuated into the pool");
        assertEq(cdp.usdcCustodyOf(pid), address(0), "pointer cleared - next action re-promotes");
        // UNCHANGED: the frozen tokens are immovable, which is the whole reason
        // the container changes hands at all.
        assertEq(usdc.balanceOf(clone), 100e18, "the frozen USDC stays in the clone");
        assertEq(IPositionCustody(clone).owner(), BUYER, "...and the clone goes to the buyer");

        emit log_named_uint("[2] frozen entry face       (CDT)", 100e18);
        emit log_named_uint("[2] NON-frozen entry face   (CDT)", 250e18);
        emit log_named_uint("[2] lot face value          (CDT)", face);
        emit log_named_uint("[2] price paid at the floor (CDT)", floorPrice);
        emit log_named_uint("[2] amplification (lot/frozen x100)", (face * 100) / 100e18);
    }
}

/// @notice Cases 3 and 4 of the SCA-L6 sweep: a zero-debt all-frozen position
///         routed to bad debt with no shortfall, and the guard that keeps a
///         mixed healthy position from ever being routed the same way.
contract N12BlacklistAuctionSolvent_ZeroDebtAndGuardTest is N12BlacklistAuctionSolventBase {
    // ===============================================================
    // 3 — ZERO-DEBT, ALL-FROZEN POSITION
    // ===============================================================

    /// @notice PINS (present behaviour): a position with NO debt at all — the
    ///         protocol's exposure is exactly zero — is still routable through
    ///         the unsold path, which closes it, wipes its collateral
    ///         accounting and hands its clone to the treasury with
    ///         `badDebt == 0`. There is no bad debt to cascade; the transfer
    ///         is pure.
    ///
    /// @dev    WHICH ASSERTION FLIPS AFTER A FIX. Under option (1)
    ///         (`insolvent(frozen @ 0)` on `startBlacklistAuction`) a zero-debt
    ///         position is never insolvent (`CdpInternal.sol:326` — `cv == 0`
    ///         returns `debt > 0`), so the `startBlacklistAuction` call flips
    ///         to a revert and the whole conclude leg becomes unreachable. Note
    ///         the SECOND-ORDER effect the owner must weigh: the zero-face
    ///         escape (`Auction.sol:1027-1039`, owner ruling 2026-08-27) exists
    ///         precisely so an unsellable frozen lot can expire into the
    ///         write-off, and `routeFrozenToBadDebt` is `onlyAuction` — so a
    ///         solvency gate on the START closes that exit for any position
    ///         that is frozen but not insolvent. A fix must keep an all-frozen
    ///         position reachable some other way, or it re-opens the PHASE-C
    ///         wedge. `assertEq(disco.reservedTotal(), 0)` stays true under
    ///         every option; it is what proves the route carries no protocol
    ///         benefit here.
    function test_SCAL6_zeroDebtAllFrozen_unsoldRouteClosesThePositionWithNoBadDebt() public {
        // N10 direction: the adversary wants the borrower's clone to end up
        // with the PROTOCOL rather than with the borrower, so that any later
        // issuer un-freeze pays the treasury; it costs them two permissionless
        // calls seven days apart and no capital whatsoever.
        vm.startPrank(ALICE);
        uint256 pid = cdp.deposit(0, ALICE, _funds(ATOM, 1e18)); // dust seed creates the position
        usdc.approve(address(cdp), type(uint256).max);
        cdp.deposit(pid, ALICE, _funds(USDC, 100e18));
        address clone = cdp.usdcCustodyOf(pid);
        cdp.withdraw(pid, _funds(ATOM, 1e18)); // ⇒ every remaining entry is custodied
        vm.stopPrank();
        usdc.blacklist(clone);

        assertEq(cdp.positionDebt(pid), 0, "fixture: the position owes nothing");
        (,,,, uint256 clenBefore,) = cdp.position(pid);
        assertEq(clenBefore, 1, "fixture: USDC-only");

        // --- control: the protocol is NOT at risk -------------------------
        // Zero debt can never be insolvent, at any price for the frozen entry.
        _assertProtocolNotAtRisk(pid);

        vm.prank(ATTACKER);
        auction.startBlacklistAuction(pid);
        (, uint256 face,,) = cdp.quoteFrozenAuction(pid);
        assertEq(face, 100e18, "a real, non-zero lot");

        skip(uint256(auction.blacklistAuctionDuration()) + 1);

        uint256 reservedBefore = disco.reservedTotal();
        vm.expectEmit(true, true, true, true, address(cdp));
        emit Cdp.FrozenRoutedToBadDebt(pid, clone, TREASURY, 100e18, 0);
        vm.prank(ATTACKER);
        auction.concludeUnsoldBlacklistAuction(pid);

        assertEq(disco.reservedTotal() - reservedBefore, 0, "badDebt == 0: nothing was queued to the cascade");
        (,, uint256 pendingInterest,, uint256 clenAfter,) = cdp.position(pid);
        assertEq(clenAfter, 0, "collateral accounting wiped");
        assertEq(pendingInterest, 0, "no interest stranded");
        assertEq(cdp.positionDebt(pid), 0, "there was never any debt to write off");
        assertEq(cdp.usdcCustodyOf(pid), address(0), "clone detached from the position");
        // WHERE THE CLONE ENDS UP: the protocol treasury (Cdp.sol:4150-4158),
        // NOT the borrower. The 100 USDC are still physically inside it; if
        // the issuer ever un-freezes, `claim` pays the treasury.
        assertEq(IPositionCustody(clone).owner(), TREASURY, "clone handed to the protocol treasury");
        assertTrue(IPositionCustody(clone).detached(), "clone is in detached (owner-claimable) mode");
        assertEq(usdc.balanceOf(clone), 100e18, "the frozen balance is intact inside it");

        // The position is gone: a second route finds nothing.
        vm.expectRevert(abi.encodeWithSelector(Auction.BlacklistAuctionNotFound.selector, pid));
        auction.concludeUnsoldBlacklistAuction(pid);

        emit log_named_uint("[3] debt at close           (CDT)", 0);
        emit log_named_uint("[3] badDebt queued          (CDT)", disco.reservedTotal() - reservedBefore);
        emit log_named_uint("[3] clone face value        (CDT)", face);
        emit log_named_uint("[3] clone USDC to TREASURY  (raw)", usdc.balanceOf(clone));
    }

    // ===============================================================
    // 4 — THE GUARD THAT DOES HOLD
    // ===============================================================

    /// @notice PINS THE GUARD, not the defect: a position still holding one
    ///         SEIZABLE (non-frozen) entry can NEVER be routed to bad debt —
    ///         `routeFrozenToBadDebt` wipes ALL collateral accounting, so
    ///         letting one frozen entry through would hand the owner's good
    ///         collateral to the cascade for free (`Cdp.sol:4058-4071`).
    ///         The sweep found this predicate CORRECT; pinning it here stops a
    ///         future SCA-L6 fix from weakening it while relaxing something
    ///         else in the same file.
    ///
    ///         It also records the WEDGE the sweep predicted: once the window
    ///         expires, a mixed healthy position's auction record can be
    ///         neither settled (expired), nor cancelled (still frozen), nor
    ///         concluded (not all frozen), nor restarted (record still live).
    ///
    /// @dev    WHICH ASSERTION FLIPS AFTER A FIX. Under option (1) the
    ///         `startBlacklistAuction` call flips to a revert and the four
    ///         wedge assertions disappear with it — the wedge is a CONSEQUENCE
    ///         of the missing precondition, so fixing the precondition is also
    ///         what un-wedges this. Under option (2) the record still opens but
    ///         the wedge persists unchanged. `FrozenRoutingRequiresAllFrozen`
    ///         itself must flip under NO option: if any change makes this
    ///         `concludeUnsoldBlacklistAuction` succeed, that change is a
    ///         regression, not a fix.
    function test_SCAL6_guardHolds_mixedHealthyPositionCannotBeRoutedToBadDebt() public {
        // N10 direction: the adversary wants the SEIZABLE ATOM to be swallowed
        // by the bad-debt route alongside the frozen USDC; the guard makes
        // that cost infinite — the call cannot succeed at any price, and all
        // they achieve is wedging the auction record.
        (uint256 pid, address clone) = _openSolventMixed(1_000e18, 100e18, 100e18);

        // --- control: the protocol is NOT at risk -------------------------
        _assertProtocolNotAtRisk(pid);

        vm.prank(ATTACKER);
        auction.startBlacklistAuction(pid);

        skip(uint256(auction.blacklistAuctionDuration()) + 1);

        // THE GUARD.
        vm.prank(ATTACKER);
        vm.expectRevert(abi.encodeWithSelector(Cdp.FrozenRoutingRequiresAllFrozen.selector, pid));
        auction.concludeUnsoldBlacklistAuction(pid);

        // THE WEDGE — every other exit is shut too.
        vm.prank(BUYER);
        vm.expectRevert(abi.encodeWithSelector(Auction.BlacklistAuctionExpired.selector, pid));
        auction.settleBlacklistAuction(pid, type(uint256).max);

        vm.prank(ALICE);
        vm.expectRevert(abi.encodeWithSelector(Auction.CloneStillFrozen.selector, pid));
        auction.cancelBlacklistAuction(pid);

        vm.prank(ATTACKER);
        vm.expectRevert(abi.encodeWithSelector(Auction.BlacklistAuctionActive.selector, pid));
        auction.startBlacklistAuction(pid);

        // The position itself is untouched by the failed route.
        (,,,, uint256 clen,) = cdp.position(pid);
        assertEq(clen, 2, "owner keeps BOTH entries");
        assertGt(cdp.positionDebt(pid), 0, "debt untouched");
        assertEq(cdp.usdcCustodyOf(pid), clone, "clone still attached to the position");
        // `owner` is the DETACHED-mode owner and stays unset while the clone is
        // CDP-controlled (PositionCustody.sol:95,316-321) — nobody took it.
        assertEq(IPositionCustody(clone).owner(), address(0), "clone not detached to anyone");
        assertFalse(IPositionCustody(clone).detached(), "clone still in attached mode");
        assertEq(IPositionCustody(clone).cdp(), address(cdp), "...and still controlled by the CDP");
        (,,,,,,, bool stillLive) = auction.blacklistAuctions(pid);
        assertTrue(stillLive, "the auction record WEDGES: it cannot be retired by any path");
    }
}

/// @notice Case 5 of the SCA-L6 sweep: the PRICED set and the DELIVERED set
///         are read at two different times, and the gap between them was a
///         bidder-loss axis the whole-clone lot did not have.
/// @dev    WHY THE FROZEN-ONLY LOT CREATED THIS AND THE OLD LOT DID NOT.
///         Pre-change `quoteFrozenAuction` priced EVERY custodied entry and
///         `extractFrozenCollateral` delivered the WHOLE CLONE, so freeze
///         state entered neither side and could not move them apart. The
///         frozen-only lot puts `_isFrozenFor` on BOTH sides — priced at
///         `startBlacklistAuction`, delivered at `extractFrozenCollateral` —
///         while `settleBlacklistAuction` took only a `positionId`, with no
///         minimum-received and no expected-lot. Anything that unfreezes an
///         entry in between shrank the lot without shrinking the bill.
///         (Settlement now also takes a `maxPrice`; see
///         `N12BlacklistAuctionSolvent_QuoteIntegrityTest` below.)
///
///         WHO DOES IT. The issuer, by lifting a freeze (driven here, because
///         it is deterministic). But the most MOTIVATED caller is the
///         BORROWER: `Cdp.probeFrozen` is permissionless and CLEARS a stale
///         `observedFrozen` whenever the live probe reads healthy, so a
///         borrower whose entry is frozen only by the recorded flag can shrink
///         their own lot, keep the entry, and still have the buyer's proceeds
///         applied to their own debt. Same mechanism, same arithmetic; the
///         issuer path is simply the one a test can drive without staging an
///         unknown-ABI seizure.
///
///         WHAT PINS THE FIX: `Auction._effectiveFrozenFace` re-reads
///         `Cdp.quoteFrozenAuction` at settlement and charges off THAT number,
///         with no cap against the start snapshot (owner ruling 2026-09-19,
///         "charge for what's delivered, simple"). The snapshot survives only
///         as the degraded-oracle fallback.
///
///         REGRESSION IF: `settleBlacklistAuction` (or
///         `blacklistAuctionPrice`) goes back to decaying the stored
///         `frozenFaceValue` directly. The `assertEq` on the buyer's CDT delta
///         is the assertion that flips — it would read 346.5e18 again.
///
///         SMALL ON PURPOSE (playbook T10): solc 0.8.28 ICEs with "Tag too
///         large for reserved space" when one test contract carries too many
///         cases.
contract N12BlacklistAuctionSolvent_SettlementRepricingTest is N12BlacklistAuctionSolventBase {
    /// @notice PINS THE INVARIANT, SHRINK HALF: whenever the delivered lot can
    ///         be valued at settlement, the winner pays the discounted oracle
    ///         face of the lot ACTUALLY DELIVERED — exactly, not merely at
    ///         most. Here the lot shrinks, so "exactly" means the charge comes
    ///         DOWN with it.
    /// @dev    THE GROWTH HALF of the same equality lives in
    ///         `N12BlacklistAuctionSolvent_ChargeForWhatIsDeliveredTest`
    ///         (separate contract: solc 0.8.28 ICEs with "Tag too large for
    ///         reserved space" when one test contract carries too many cases).
    ///         Both halves are needed, because the pre-2026-09-19 code passed
    ///         this one and failed that one: `min(liveFace, snapshot)` bounded
    ///         the charge from above only.
    ///
    ///         TWO WEAKER FORMS OF THIS CLAIM ARE RETIRED, and neither may come
    ///         back. "Can never pay for an entry they do not receive" was false
    ///         under the old `min` cap by SUBSTITUTION — a priced entry
    ///         unfreezes while an equal-or-more-valuable one freezes, the live
    ///         face does not fall, `min` returns the snapshot, and the winner
    ///         pays the full start price for a basket containing none of the
    ///         original entry. "Never pays MORE than the face delivered" was
    ///         true but one-sided, and the side it left open is precisely the
    ///         growth residual. Under the equality, per-entry payment holds
    ///         again as a corollary: the charge is derived from nothing but the
    ///         delivered set.
    function test_SCAL6_settlementReprice_unfrozenEntryIsNotPaidFor() public {
        // ATOM 1_000 (never frozen) + USDC 100 + USDT 250, all custodied and
        // all in the one clone. BOTH fiat legs are frozen, so the opening lot
        // is 350e18 of face.
        vm.startPrank(ALICE);
        uint256 pid = cdp.deposit(0, ALICE, _funds(ATOM, 1_000e18));
        usdc.approve(address(cdp), type(uint256).max);
        cdp.deposit(pid, ALICE, _funds(USDC, 100e18));
        usdt.approve(address(cdp), type(uint256).max);
        cdp.deposit(pid, ALICE, _funds(USDT, 250e18));
        cdp.increaseDebt(pid, ATOM, 100e18);
        vm.stopPrank();
        address clone = cdp.usdcCustodyOf(pid);

        usdc.blacklist(clone);
        usdt.blacklist(clone);
        assertTrue(cdp.isCloneBlacklisted(pid, USDC), "fixture: USDC frozen");
        assertTrue(cdp.isCloneBlacklisted(pid, USDT), "fixture: USDT frozen");

        vm.prank(ATTACKER);
        auction.startBlacklistAuction(pid);

        (,, uint256 recordedFace,,,,,) = auction.blacklistAuctions(pid);
        assertEq(recordedFace, 350e18, "START: the snapshot prices BOTH frozen entries");
        assertEq(auction.blacklistAuctionPrice(pid), 346.5e18, "START: 1% opening discount on 350e18");

        // --- the lot shrinks AFTER it was priced ---------------------------
        usdt.unBlacklist(clone);
        assertFalse(cdp.isCloneBlacklisted(pid, USDT), "USDT is healthy again");
        (, uint256 liveFace,,) = cdp.quoteFrozenAuction(pid);
        assertEq(liveFace, 100e18, "the DELIVERABLE lot is now the USDC entry alone");

        // The quote follows the lot down. The stored snapshot is untouched —
        // it is the degraded-oracle FALLBACK, not the charge and no longer a
        // ceiling, so it plays no part while the live quote is trustworthy.
        assertEq(auction.blacklistAuctionPrice(pid), 99e18, "the quoted price re-prices onto the smaller lot");
        (,, uint256 faceStillStored,,,,,) = auction.blacklistAuctions(pid);
        assertEq(faceStillStored, 350e18, "...without rewriting the start snapshot");

        // --- and so does the bill ------------------------------------------
        uint256 buyerBefore = cdt.balanceOf(BUYER);
        vm.prank(BUYER);
        uint256 paid = auction.settleBlacklistAuction(pid, type(uint256).max);

        // THE ASSERTION THIS TEST EXISTS FOR. Pre-fix this was 346.5e18: the
        // buyer paid for 350e18 of face and received 100e18 of it.
        assertEq(paid, 99e18, "charged on the DELIVERED lot, not the start snapshot");
        assertEq(buyerBefore - cdt.balanceOf(BUYER), 99e18, "...and that is what actually left the buyer");

        // Delivery matches what was charged, on both sides of the line.
        assertEq(IPositionCustody(clone).owner(), BUYER, "the container went to the buyer");
        assertEq(usdc.balanceOf(clone), 100e18, "the frozen USDC travelled with it - that is the lot");
        assertEq(usdt.balanceOf(clone), 0, "the un-frozen USDT did NOT travel");
        assertEq(usdt.balanceOf(address(cdp)), 250e18, "...it was evacuated back into the pool");
        (bytes32[] memory assetsAfter, uint256[] memory amountsAfter,,,,,,,) = cdp.positionCollateral(pid, ALICE);
        assertEq(assetsAfter.length, 2, "the position keeps ATOM and the un-frozen USDT");
        assertEq(amountsAfter[0], 1_000e18, "ATOM recorded amount is untouched");
    }

    /// @notice The degenerate end of the same axis: EVERY frozen entry
    ///         unfreezes before settlement, so there is nothing left to sell —
    ///         and the custody container must not walk away for free.
    /// @dev    REGRESSION IF: the post-revaluation `NothingToAuction` check in
    ///         `settleBlacklistAuction` is dropped, or is moved back onto the
    ///         start snapshot. The lot would then price at 0, the buyer would
    ///         pay nothing, and `extractFrozenCollateral` would still `detach`
    ///         the clone to them — a free container, with the borrower's
    ///         healthy balances only just evacuated out of it. Note the start
    ///         snapshot here is a healthy 100e18, so a check on the snapshot
    ///         would NOT catch this: the refusal has to be about the live face.
    function test_SCAL6_settlementReprice_fullyUnfrozenLotCannotBeTakenForFree() public {
        vm.startPrank(ALICE);
        uint256 pid = cdp.deposit(0, ALICE, _funds(ATOM, 1_000e18));
        usdc.approve(address(cdp), type(uint256).max);
        cdp.deposit(pid, ALICE, _funds(USDC, 100e18));
        cdp.increaseDebt(pid, ATOM, 100e18);
        vm.stopPrank();
        address clone = cdp.usdcCustodyOf(pid);

        usdc.blacklist(clone);
        vm.prank(ATTACKER);
        auction.startBlacklistAuction(pid);
        assertEq(auction.blacklistAuctionPrice(pid), 99e18, "opened on a real 100e18 lot");

        usdc.unBlacklist(clone);
        assertEq(auction.blacklistAuctionPrice(pid), 0, "nothing frozen left: the lot is worth 0");

        vm.prank(BUYER);
        vm.expectRevert(abi.encodeWithSelector(Auction.NothingToAuction.selector, pid));
        auction.settleBlacklistAuction(pid, type(uint256).max);

        // The position is exactly as it was; the clone is still its own.
        assertEq(cdp.usdcCustodyOf(pid), clone, "the container stayed with the position");
        assertEq(IPositionCustody(clone).owner(), address(0), "nobody took it");
        assertEq(usdc.balanceOf(clone), 100e18, "and the USDC is still inside it");
    }
}

/// @notice Case 6 of the SCA-L6 sweep: the two things settlement could not
///         tell apart — an entry worth NOTHING and an entry nobody can VALUE —
///         and the consent the buyer was never asked for.
/// @dev    (A) UNKNOWN IS NOT ZERO. `Cdp._resolvePricesView` (`Cdp.sol:5768`)
///         wraps `oracle.getPrice` in a `try/catch` and maps every failure to
///         `prices[i] = 0`, and the same 0 arrives from a tripped circuit
///         breaker, an unsafe or stale feed, a missing route and an unset
///         oracle. `quoteFrozenAuction` then accumulated `faceValue` straight
///         over those zeros, so a frozen entry whose feed degraded after the
///         auction opened contributed NOTHING to the charge — while remaining
///         FROZEN, and therefore remaining inside the container that
///         `extractFrozenCollateral` detaches to the winner. The winner got it
///         free, and `_effectiveFrozenFace`'s `min` actively SELECTED that
///         shrunken number over the honest start snapshot. Because every route
///         collapses to the same 0, fixing any one of them is not the fix: the
///         discrimination has to happen where the zeros are summed, which is
///         why `quoteFrozenAuction` now returns `bool fullyPriced`.
///
///         (B) CONSENT WAS INFERRED. `settleBlacklistAuction(uint256)` treated
///         the start snapshot as a ceiling the buyer had agreed to. The buyer
///         never saw it — they signed an ERC20 allowance and the contract
///         spent whatever the decay curve said at inclusion. `maxPrice` makes
///         the ceiling the buyer's own number.
///
///         REGRESSION IF: `_effectiveFrozenFace` drops the `fullyPriced` gate
///         and goes back to `min(liveFace, snapshot)` unconditionally (case A
///         flips from 346.5e18 back to 99e18 — the buyer paying for one entry
///         and receiving two); or `maxPrice` stops being enforced, or is
///         checked AFTER the auction record is cleared (cases B1/B2).
///
///         THE SNAPSHOT FALLBACK IS CONDITIONAL (2026-09-19). Case A takes the
///         snapshot branch only because the START quote was itself a
///         valuation. When it was NOT — an auction opened while the feed was
///         already down — the snapshot is a LOWER BOUND and charging off it is
///         the same defect one moment earlier; see
///         `N12BlacklistAuctionSolvent_DegradedStartTest`, which drives that
///         and the `BlacklistLotUnpriceable` refusal.
///
///         THE DEGRADATION IS DRIVEN AS A ZERO PRICE, not a reverting adapter,
///         because that is the shape `_resolvePricesView` normalises every
///         other route into — it is the LAST common point before the sum, so
///         it is the one worth pinning.
///
///         SMALL ON PURPOSE (playbook T10): solc 0.8.28 ICEs with "Tag too
///         large for reserved space" when one test contract carries too many
///         cases.
contract N12BlacklistAuctionSolvent_QuoteIntegrityTest is N12BlacklistAuctionSolventBase {
    /// @notice A frozen entry that becomes UNPRICEABLE between start and
    ///         settlement must NOT reduce the charge — it is still delivered.
    function test_SCAL6_degradedOracle_unpriceableEntryDoesNotDiscountTheCharge() public {
        // ATOM 1_000 (never frozen) + USDC 100 + USDT 250, one clone. Both
        // fiat legs frozen ⇒ the opening lot is 350e18 of face.
        vm.startPrank(ALICE);
        uint256 pid = cdp.deposit(0, ALICE, _funds(ATOM, 1_000e18));
        usdc.approve(address(cdp), type(uint256).max);
        cdp.deposit(pid, ALICE, _funds(USDC, 100e18));
        usdt.approve(address(cdp), type(uint256).max);
        cdp.deposit(pid, ALICE, _funds(USDT, 250e18));
        cdp.increaseDebt(pid, ATOM, 100e18);
        vm.stopPrank();
        address clone = cdp.usdcCustodyOf(pid);

        usdc.blacklist(clone);
        usdt.blacklist(clone);

        vm.prank(ATTACKER);
        auction.startBlacklistAuction(pid);
        (,, uint256 recordedFace,,,,,) = auction.blacklistAuctions(pid);
        assertEq(recordedFace, 350e18, "START: the snapshot prices BOTH frozen entries");
        assertEq(auction.blacklistAuctionPrice(pid), 346.5e18, "START: 1% opening discount on 350e18");

        // --- the FEED degrades; the LOT does not -------------------------
        // Nothing about the position changed: USDT is still frozen, still in
        // the clone, still on the way to the winner. Only the oracle stopped
        // answering for it.
        oracle.setPrice(USDT, 0);
        assertTrue(cdp.isCloneBlacklisted(pid, USDT), "USDT is STILL frozen: the lot did not shrink");

        (, uint256 liveFace,, bool fullyPriced) = cdp.quoteFrozenAuction(pid);
        assertEq(liveFace, 100e18, "the quote can only value the USDC leg...");
        assertFalse(fullyPriced, "...and says so: this is a LOWER BOUND, not a valuation");

        // THE ASSERTION THIS TEST EXISTS FOR, on the view first.
        assertEq(
            auction.blacklistAuctionPrice(pid),
            346.5e18,
            "a degraded oracle does NOT discount the charge (pre-fix: 99e18)"
        );

        uint256 buyerBefore = cdt.balanceOf(BUYER);
        vm.prank(BUYER);
        uint256 paid = auction.settleBlacklistAuction(pid, type(uint256).max);

        assertEq(paid, 346.5e18, "charged on the snapshot taken when pricing worked");
        assertEq(buyerBefore - cdt.balanceOf(BUYER), 346.5e18, "...and that is what actually left the buyer");

        // THE OTHER HALF OF THE ARGUMENT: the delivered set did not shrink
        // with the feed, which is the whole reason the charge must not.
        assertEq(IPositionCustody(clone).owner(), BUYER, "the container went to the buyer");
        assertEq(usdc.balanceOf(clone), 100e18, "the priceable frozen entry travelled");
        assertEq(usdt.balanceOf(clone), 250e18, "the UNPRICEABLE frozen entry travelled too - it was never free");
    }

    /// @notice B1 — a settlement whose price exceeds the buyer's maximum
    ///         reverts, and leaves everything exactly as it was.
    function test_SCAL6_settleAboveMaxPriceReverts() public {
        (uint256 pid, address clone) = _openSolventMixed(1_000e18, 100e18, 50e18);
        vm.prank(ATTACKER);
        auction.startBlacklistAuction(pid);

        uint256 price = auction.blacklistAuctionPrice(pid);
        assertEq(price, 99e18, "1% opening discount on the 100e18 frozen lot");

        uint256 buyerBefore = cdt.balanceOf(BUYER);
        uint256 debtBefore = cdp.positionDebt(pid);
        vm.prank(BUYER);
        vm.expectRevert(abi.encodeWithSelector(Auction.BlacklistPriceAboveMax.selector, pid, price, price - 1));
        auction.settleBlacklistAuction(pid, price - 1);

        // CHECKED BEFORE ANY STATE MOVED: the refusal costs the caller nothing
        // but gas, and the auction is still there to be taken later.
        assertEq(cdt.balanceOf(BUYER), buyerBefore, "no CDT left the buyer");
        (,,,,,,, bool stillLive) = auction.blacklistAuctions(pid);
        assertTrue(stillLive, "the auction record survived the refusal");
        assertEq(IPositionCustody(clone).owner(), address(0), "nobody took the container");
        assertEq(cdp.usdcCustodyOf(pid), clone, "...and it is still the position's");
        assertEq(cdp.positionDebt(pid), debtBefore, "the debt was not touched");
    }

    /// @notice B2 — a settlement AT the buyer's maximum succeeds, at exactly
    ///         the quoted price.
    function test_SCAL6_settleAtMaxPriceSucceeds() public {
        (uint256 pid, address clone) = _openSolventMixed(1_000e18, 100e18, 50e18);
        vm.prank(ATTACKER);
        auction.startBlacklistAuction(pid);

        uint256 price = auction.blacklistAuctionPrice(pid);
        assertEq(price, 99e18, "1% opening discount on the 100e18 frozen lot");

        uint256 buyerBefore = cdt.balanceOf(BUYER);
        vm.prank(BUYER);
        uint256 paid = auction.settleBlacklistAuction(pid, price);

        assertEq(paid, price, "settled at exactly the quoted price");
        assertEq(buyerBefore - cdt.balanceOf(BUYER), price, "...and that is what left the buyer");
        assertEq(IPositionCustody(clone).owner(), BUYER, "the container went to the buyer");
        assertEq(usdc.balanceOf(clone), 100e18, "the frozen USDC travelled with it");
        assertEq(cdp.positionDebt(pid), 0, "the proceeds cleared the 50e18 debt");
    }
}

/// @notice Case 7 of the SCA-L6 sweep, GROWTH HALF: "charge for what's
///         delivered, simple" (owner ruling 2026-09-19). The `min(liveFace,
///         startSnapshot)` cap is GONE, so a lot that grew between start and
///         settlement is charged at its LARGER live face instead of handing
///         the newly-frozen entry to the buyer for nothing.
/// @dev    WHAT THE CAP WAS FOR, AND WHY IT COULD GO. It existed because
///         settlement carried no maximum-paid argument: a face that grew after
///         the bid would have spent a buyer's standing ERC20 allowance on terms
///         they never agreed to, so the start snapshot stood in for consent the
///         buyer had never actually given. `maxPrice` now carries that consent
///         explicitly, and the stand-in was never free — it paid for itself out
///         of the BORROWER's collateral, one-sidedly, in the bidder's favour.
///
///         THE RESIDUAL THIS CLOSES was recorded as accepted in
///         `specs/CAPITAL_LOSS_SURFACE.md` CU-6, `specs/FROZEN_COLLATERAL.md`,
///         `specs/SPEC_MAP.md` (`CU.port.auction_lot_is_frozen_only`) and
///         `audit/artifacts-2026-07/03-KNOWN-BY-DESIGN.md`, in two phrasings —
///         "a lot that GROWS is still charged the smaller start face" and "an
///         entry that FREEZES mid-auction still travels for free". Same
///         mechanism, same residual; all sites are now marked CLOSED, and this
///         test is what keeps them honest.
///
///         REGRESSION IF: `_effectiveFrozenFace` re-adds any cap against
///         `frozenFaceValue` (the charge drops from 346.5e18 back to 99e18 and
///         the borrower loses 250e18 of face for nothing).
///
///         SMALL ON PURPOSE (playbook T10): solc 0.8.28 ICEs with "Tag too
///         large for reserved space" when one test contract carries too many
///         cases, which is why this is not folded into
///         `N12BlacklistAuctionSolvent_SettlementRepricingTest`.
contract N12BlacklistAuctionSolvent_ChargeForWhatIsDeliveredTest is N12BlacklistAuctionSolventBase {
    /// @notice PINS THE INVARIANT, GROWTH HALF: whenever the delivered lot can
    ///         be valued at settlement, the winner pays the discounted oracle
    ///         face of the lot ACTUALLY DELIVERED — exactly, not merely at
    ///         most. A second entry freezes after the auction opens; it travels
    ///         with the container, so it is charged for.
    function test_SCAL6_lotThatGrowsAfterTheStartIsChargedFor() public {
        // ATOM 1_000 (never frozen) + USDC 100 + USDT 250, all custodied and
        // all in the one clone. Only USDC is frozen at the start, so the
        // opening lot is 100e18 of face.
        vm.startPrank(ALICE);
        uint256 pid = cdp.deposit(0, ALICE, _funds(ATOM, 1_000e18));
        usdc.approve(address(cdp), type(uint256).max);
        cdp.deposit(pid, ALICE, _funds(USDC, 100e18));
        usdt.approve(address(cdp), type(uint256).max);
        cdp.deposit(pid, ALICE, _funds(USDT, 250e18));
        cdp.increaseDebt(pid, ATOM, 100e18);
        vm.stopPrank();
        address clone = cdp.usdcCustodyOf(pid);

        usdc.blacklist(clone);
        vm.prank(ATTACKER);
        auction.startBlacklistAuction(pid);

        (,, uint256 recordedFace, bool startFullyPriced,,,,) = auction.blacklistAuctions(pid);
        assertEq(recordedFace, 100e18, "START: the snapshot prices the USDC leg alone");
        assertTrue(startFullyPriced, "START: and it is a real valuation, not a lower bound");
        assertEq(auction.blacklistAuctionPrice(pid), 99e18, "START: 1% opening discount on 100e18");

        // --- the lot GROWS after it was priced -----------------------------
        // The real issuer freezes a second, valuable entry. Nothing here is
        // attacker-driven: an attacker's own token is worthless by
        // construction, so the only way this case pays is for the borrower's
        // own good collateral to be caught.
        usdt.blacklist(clone);
        assertTrue(cdp.isCloneBlacklisted(pid, USDT), "USDT is frozen too now");
        (, uint256 liveFace,, bool fullyPriced) = cdp.quoteFrozenAuction(pid);
        assertEq(liveFace, 350e18, "the DELIVERABLE lot is now BOTH fiat legs");
        assertTrue(fullyPriced, "...and every bit of it is priceable");

        // The quote follows the lot UP. Pre-fix it was pinned at 99e18 by
        // `min(liveFace, snapshot)`.
        uint256 grownPrice = auction.blacklistAuctionPrice(pid);
        assertEq(grownPrice, 346.5e18, "the quote re-prices onto the BIGGER lot");
        (,, uint256 faceStillStored,,,,,) = auction.blacklistAuctions(pid);
        assertEq(faceStillStored, 100e18, "...without rewriting the start snapshot");

        // --- THE BUYER'S OWN LIMIT IS WHAT PROTECTS THEM -------------------
        // This is the protection the `min` cap used to stand in for. A buyer
        // who quoted 99e18 and did not re-quote is refused, not surprised.
        uint256 staleQuote = 99e18;
        uint256 buyerBefore = cdt.balanceOf(BUYER);
        vm.prank(BUYER);
        vm.expectRevert(abi.encodeWithSelector(Auction.BlacklistPriceAboveMax.selector, pid, grownPrice, staleQuote));
        auction.settleBlacklistAuction(pid, staleQuote);
        assertEq(cdt.balanceOf(BUYER), buyerBefore, "the refusal cost the buyer nothing");

        // --- and a buyer who accepts the new price pays it -----------------
        vm.prank(BUYER);
        uint256 paid = auction.settleBlacklistAuction(pid, type(uint256).max);

        // THE ASSERTION THIS TEST EXISTS FOR. Pre-fix this was 99e18: the
        // buyer paid for 100e18 of face and received 350e18 of it, and the
        // 250e18 difference came out of the BORROWER's collateral.
        assertEq(paid, 346.5e18, "charged on the DELIVERED lot, not the smaller start snapshot");
        assertEq(buyerBefore - cdt.balanceOf(BUYER), 346.5e18, "...and that is what actually left the buyer");

        // Delivery matches what was charged, on both sides of the line.
        assertEq(IPositionCustody(clone).owner(), BUYER, "the container went to the buyer");
        assertEq(usdc.balanceOf(clone), 100e18, "the originally-frozen USDC travelled with it");
        assertEq(usdt.balanceOf(clone), 250e18, "and so did the late arrival - which is why it was charged for");
        (bytes32[] memory assetsAfter, uint256[] memory amountsAfter,,,,,,,) = cdp.positionCollateral(pid, ALICE);
        assertEq(assetsAfter.length, 1, "the position keeps ATOM alone; both fiat legs were sold");
        assertEq(amountsAfter[0], 1_000e18, "ATOM recorded amount is untouched");
        assertEq(cdp.positionDebt(pid), 0, "the proceeds cleared the debt");
    }
}

/// @notice Case 8 of the SCA-L6 sweep: an auction OPENED while a feed was
///         already degraded. The start snapshot is then a LOWER BOUND, not a
///         valuation, and `startBlacklistAuction` now stamps
///         `startFullyPriced` alongside it so settlement can tell.
/// @dev    WHAT WENT WRONG BEFORE. `startBlacklistAuction` read the start
///         quote's `fullyPriced` flag and threw it away. The understated
///         snapshot then acted as a CEILING for the whole seven-day window:
///         the lot stayed cheap even after the oracle recovered, because
///         `min(liveFace, snapshot)` kept selecting the number taken during the
///         outage. Both halves are closed — the cap is gone (so a recovered
///         live face is charged outright) and a degraded snapshot is never
///         charged off at all.
///
///         WHY THE START IS STILL ALLOWED WHILE DEGRADED. Refusing it would
///         sever the only route to a write-off:
///         `Cdp.routeFrozenToBadDebt` is `onlyAuction` and
///         `Auction.concludeUnsoldBlacklistAuction` requires an EXISTING
///         auction, so a position that could not open one during an outage
///         would be stranded with unwritable-off debt. The flag is recorded,
///         not enforced at the door.
///
///         REGRESSION IF: `startBlacklistAuction` goes back to discarding the
///         flag (the recovery case flips from 346.5e18 to 99e18, and the
///         both-degraded case silently charges off a lower bound instead of
///         reverting).
///
///         SMALL ON PURPOSE (playbook T10): see the note on
///         `N12BlacklistAuctionSolvent_QuoteIntegrityTest`.
contract N12BlacklistAuctionSolvent_DegradedStartTest is N12BlacklistAuctionSolventBase {
    /// @dev ATOM 1_000 (never frozen) + USDC 100 + USDT 250, one clone, BOTH
    ///      fiat legs frozen — then the USDT feed goes down BEFORE the auction
    ///      opens, so the snapshot sees only the USDC leg.
    function _openOnADegradedFeed() internal returns (uint256 pid, address clone) {
        vm.startPrank(ALICE);
        pid = cdp.deposit(0, ALICE, _funds(ATOM, 1_000e18));
        usdc.approve(address(cdp), type(uint256).max);
        cdp.deposit(pid, ALICE, _funds(USDC, 100e18));
        usdt.approve(address(cdp), type(uint256).max);
        cdp.deposit(pid, ALICE, _funds(USDT, 250e18));
        cdp.increaseDebt(pid, ATOM, 100e18);
        vm.stopPrank();
        clone = cdp.usdcCustodyOf(pid);

        usdc.blacklist(clone);
        usdt.blacklist(clone);
        // The feed goes down while both legs are frozen and deliverable.
        oracle.setPrice(USDT, 0);

        vm.prank(ATTACKER);
        auction.startBlacklistAuction(pid);

        (,, uint256 recordedFace, bool startFullyPriced,,,,) = auction.blacklistAuctions(pid);
        assertEq(recordedFace, 100e18, "START: the snapshot could only value the USDC leg");
        assertFalse(startFullyPriced, "START: and it is recorded as a LOWER BOUND, not a valuation");
    }

    /// @notice PINS: an auction started during an outage is NOT permanently
    ///         cheap. Once pricing recovers the charge is the full live face.
    function test_SCAL6_degradedStart_isNotPermanentlyCheapOncePricingRecovers() public {
        (uint256 pid, address clone) = _openOnADegradedFeed();

        // While the feed is still down there is no honest number at all: the
        // live quote is a lower bound AND so is the snapshot.
        vm.expectRevert(abi.encodeWithSelector(Auction.BlacklistLotUnpriceable.selector, pid));
        auction.blacklistAuctionPrice(pid);

        // --- the oracle recovers; the lot never changed --------------------
        oracle.setPrice(USDT, 1e18);
        (, uint256 liveFace,, bool fullyPriced) = cdp.quoteFrozenAuction(pid);
        assertEq(liveFace, 350e18, "the lot was always BOTH legs; only the feed had been down");
        assertTrue(fullyPriced, "...and it is priceable again");

        // THE ASSERTION THIS TEST EXISTS FOR. Pre-fix the understated 100e18
        // snapshot capped the charge at 99e18 for the rest of the window.
        assertEq(
            auction.blacklistAuctionPrice(pid), 346.5e18, "the recovered live face is charged (pre-fix: 99e18)"
        );

        uint256 buyerBefore = cdt.balanceOf(BUYER);
        vm.prank(BUYER);
        uint256 paid = auction.settleBlacklistAuction(pid, type(uint256).max);

        assertEq(paid, 346.5e18, "settled on the recovered valuation, not the outage snapshot");
        assertEq(buyerBefore - cdt.balanceOf(BUYER), 346.5e18, "...and that is what actually left the buyer");
        assertEq(IPositionCustody(clone).owner(), BUYER, "the container went to the buyer");
        assertEq(usdc.balanceOf(clone), 100e18, "the USDC leg travelled");
        assertEq(usdt.balanceOf(clone), 250e18, "the leg the outage had hidden travelled too - and was paid for");
    }

    /// @notice PINS: when NEITHER the live quote NOR the start snapshot is a
    ///         valuation, settlement REVERTS rather than sell a lot it cannot
    ///         price — and that refusal stays distinguishable from a lot that
    ///         is genuinely worth nothing.
    /// @dev    The two states must never collapse into one another. A lot worth
    ///         ZERO is priceable (`fullyPriced == true`, face 0) and is refused
    ///         with `NothingToAuction`, which leaves the auction to expire into
    ///         the bad-debt cascade — the ZERO-FACE ESCAPE. A lot nobody can
    ///         value reverts `BlacklistLotUnpriceable` one step earlier, inside
    ///         `_effectiveFrozenFace`, and waits for the feed instead. Same
    ///         position, same block, two different errors: that is the whole
    ///         point of `quoteFrozenAuction`'s `fullyPriced` flag.
    function test_SCAL6_neitherLiveNorSnapshotTrusted_settlementRevertsAndIsNotAZeroFace() public {
        (uint256 pid, address clone) = _openOnADegradedFeed();

        uint256 buyerBefore = cdt.balanceOf(BUYER);
        uint256 debtBefore = cdp.positionDebt(pid);
        assertGt(debtBefore, 0, "fixture: there is real debt riding on this");

        vm.prank(BUYER);
        vm.expectRevert(abi.encodeWithSelector(Auction.BlacklistLotUnpriceable.selector, pid));
        auction.settleBlacklistAuction(pid, type(uint256).max);

        // REFUSED BEFORE ANYTHING MOVED. Seven days is room to wait for the
        // feed; selling something we cannot price is worse than waiting.
        assertEq(cdt.balanceOf(BUYER), buyerBefore, "no CDT left the buyer");
        (,,,,,,, bool stillLive) = auction.blacklistAuctions(pid);
        assertTrue(stillLive, "the auction record survived the refusal");
        assertEq(IPositionCustody(clone).owner(), address(0), "nobody took the container");
        assertEq(cdp.usdcCustodyOf(pid), clone, "...and it is still the position's");
        assertEq(usdc.balanceOf(clone), 100e18, "the frozen USDC is still inside it");
        assertEq(usdt.balanceOf(clone), 250e18, "and so is the unpriceable leg");
        assertEq(cdp.positionDebt(pid), debtBefore, "the debt was not touched");

        // --- THE CONTRAST: worth NOTHING is not the same as UNPRICEABLE ----
        // Unfreeze both legs. The lot is now empty, so nothing is examined and
        // nothing is unknown: the quote is a real valuation that happens to be
        // 0, and the error CHANGES. The USDT feed is still down throughout.
        usdc.unBlacklist(clone);
        usdt.unBlacklist(clone);
        (, uint256 emptyFace,, bool fullyPriced) = cdp.quoteFrozenAuction(pid);
        assertEq(emptyFace, 0, "an empty lot is worth 0...");
        assertTrue(fullyPriced, "...and that 0 is a VALUATION, not an unknown");

        assertEq(auction.blacklistAuctionPrice(pid), 0, "the view prices it, rather than refusing to");
        vm.prank(BUYER);
        vm.expectRevert(abi.encodeWithSelector(Auction.NothingToAuction.selector, pid));
        auction.settleBlacklistAuction(pid, type(uint256).max);
    }
}
