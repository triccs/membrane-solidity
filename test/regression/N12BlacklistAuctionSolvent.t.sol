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
///         (`Auction.sol:1016`, commit `ccd0d243`) and the gated caller —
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
///         LIVE EXPOSURE IS LOW TODAY and this is pre-emptive hardening:
///         `script/DeployFullSystem.s.sol:968-983` deliberately registers NO
///         custodied denom, so no clone is ever minted and every lot quotes 0.
///         This fixture registers two custodied denoms explicitly — it is the
///         state one `setCustodiedDenom` call away.
///
///         AUCTION CONFIG IS THE DEPLOYED ONE (`DeployFullSystem.s.sol:403-410`):
///         `initialDiscount = 1%`, `discountIncrease = 1%` per 36 s, and
///         `desiredAsset == mbrnDenom` so the delay window is skipped
///         (`Auction.sol:1272`). The 99% `DISCOUNT_CAP` (`Auction.sol:150`) is
///         therefore reached at tick 98 = 3,528 s ≈ 58.8 min, inside the 7-day
///         `blacklistAuctionDuration` (`Auction.sol:293`). The floor price is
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
    ///      at `ticks == 98`; `ticks = elapsed / 36`. Auction.sol:1281-1284.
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
        // THE ONE CALL THE SHIPPED DEPLOY OMITS (DeployFullSystem.s.sol:980-983).
        cdp.setCustodiedDenom(USDC, true);
        cdp.setCustodiedDenom(USDT, true);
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

    /// @notice A position holding NON-custodied ATOM (seizable, never frozen)
    ///         plus custodied USDC that the issuer then freezes. ATOM alone
    ///         covers the debt many times over, so the protocol is not at risk.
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
    ///         Option (2) — restrict the lot to FROZEN entries — does NOT flip
    ///         anything here (USDC is the only custodied entry and it IS
    ///         frozen); it flips test 2. Option (3) — rule it intended — keeps
    ///         this file green exactly as written, which is the point of
    ///         writing it as a documenting regression.
    ///
    /// @dev    SELF-SETTLE ESCAPE. `Auction.settleBlacklistAuction` carries no
    ///         guard against the POSITION OWNER settling their own lot
    ///         (`Auction.sol:1075`), and excess proceeds are refunded to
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
        auction.startBlacklistAuction(pid); // no solvency precondition (Auction.sol:1016-1019)

        (, uint256 face, address excessTo) = cdp.quoteFrozenAuction(pid);
        assertEq(
            face,
            100e18,
            "lot = this position's one custodied entry at oracle value (Cdp.sol:3623-3651); test 2 proves it generalizes to every entry"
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
        assertEq(floorPrice, 1e18, "DISCOUNT_CAP 99% => floor is 1% of face (Auction.sol:150,1283)");

        // --- an unrelated buyer takes the lot ------------------------------
        vm.prank(BUYER);
        auction.settleBlacklistAuction(pid);

        uint256 debtAfter = cdp.positionDebt(pid);
        (,,,, uint256 clenAfter,) = cdp.position(pid);

        assertEq(clenAfter, 1, "the custodied entry was removed from a SOLVENT position");
        (bytes32[] memory assetsAfter,,,,,,,,) = cdp.positionCollateral(pid, ALICE);
        assertEq(assetsAfter[0], ATOM, "only the non-custodied entry survives");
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
    // 2 — THE AMPLIFIER: the lot is the WHOLE clone
    // ===============================================================

    /// @notice PINS (present behaviour): the auction lot is priced over EVERY
    ///         custodied entry, frozen or not, and settlement removes them all
    ///         — so one frozen dollar-denom drags a second, perfectly
    ///         transferable custodied denom out of the position with it.
    ///
    /// @dev    WHICH ASSERTION FLIPS AFTER A FIX. Option (2) of the sweep
    ///         (restrict the lot to FROZEN entries) flips exactly two lines:
    ///         `assertEq(face, 350e18)` becomes `assertEq(face, 100e18)`, and
    ///         `assertEq(clenAfter, 1)` becomes `assertEq(clenAfter, 2)` with
    ///         the surviving entries ATOM + USDT. `Cdp.quoteFrozenAuction`
    ///         (`:3623-3651`) and `Cdp._removeUsdcCollateral` (`:3708-3713`)
    ///         must then change together — they are the pricing side and the
    ///         delivery side of the same lot, and splitting them would price a
    ///         lot the settlement does not deliver. Option (1) instead makes
    ///         the `startBlacklistAuction` call revert, as in test 1.
    function test_SCAL6_amplifier_lotIncludesTheNonFrozenCustodiedDenom() public {
        // N10 direction: the adversary wants MORE of the borrower's collateral
        // inside the lot than the freeze actually touched; it costs them
        // nothing extra — the amplification is free, the lot simply prices the
        // whole clone.
        vm.startPrank(ALICE);
        uint256 pid = cdp.deposit(0, ALICE, _funds(ATOM, 1_000e18));
        usdc.approve(address(cdp), type(uint256).max);
        cdp.deposit(pid, ALICE, _funds(USDC, 100e18)); // promotes: clone is minted here
        address clone = cdp.usdcCustodyOf(pid);
        // A second custodied denom lands in the SAME clone. Once isolated the
        // pull is `IPositionCustody.pullIn` (Cdp.sol:1427), so the allowance
        // is owed to the clone, not to the CDP.
        usdt.approve(clone, type(uint256).max);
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

        (, uint256 face,) = cdp.quoteFrozenAuction(pid);
        (,, uint256 recordedFace,,,, bool live) = auction.blacklistAuctions(pid);
        assertTrue(live, "auction opened on a solvent position");
        assertEq(recordedFace, face, "the record snapshots the same face value");
        assertEq(face, 350e18, "AMPLIFIER: 100 frozen USDC + 250 UNFROZEN USDT are one lot");
        assertGt(face, 100e18, "the lot is strictly larger than the frozen entry");

        skip(SECONDS_TO_FLOOR);
        uint256 floorPrice = auction.blacklistAuctionPrice(pid);
        assertEq(floorPrice, 3.5e18, "floor is 1% of the AMPLIFIED face");

        vm.prank(BUYER);
        auction.settleBlacklistAuction(pid);

        (,,,, uint256 clenAfter,) = cdp.position(pid);
        assertEq(clenAfter, 1, "BOTH custodied entries removed - including the unfrozen one");
        (bytes32[] memory assetsAfter,,,,,,,,) = cdp.positionCollateral(pid, ALICE);
        assertEq(assetsAfter[0], ATOM, "only the pooled, non-custodied entry survives");
        assertEq(usdt.balanceOf(clone), 250e18, "the unfrozen USDT travelled with the clone");
        assertEq(IPositionCustody(clone).owner(), BUYER, "...into the buyer's hands");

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
    ///         escape (`Auction.sol:1022-1034`, owner ruling 2026-08-27) exists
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
        (, uint256 face,) = cdp.quoteFrozenAuction(pid);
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
        auction.settleBlacklistAuction(pid);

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
        (,,,,,, bool stillLive) = auction.blacklistAuctions(pid);
        assertTrue(stillLive, "the auction record WEDGES: it cannot be retired by any path");
    }
}
