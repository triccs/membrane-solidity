// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {RealWiringFixture} from "../RealWiringFixture.sol";
import {Cdp} from "../../contracts/Cdp.sol";
import {Collateral} from "../../contracts/Collateral.sol";
import {LiqQueue} from "../../contracts/LiqQueue.sol";
import {LiquidationEscrow} from "../../contracts/LiquidationEscrow.sol";
import {MembraneToken} from "../../contracts/lib/Tokenfactory.sol";
import {MembraneConstants} from "../../contracts/lib/Constants.sol";

/// @title  OQ-12 — the STEP 6 monotone check locks partial liquidation out of
///         a band BELOW 100% LTV
///
/// @notice `Cdp.liquidate` STEP 6 (owner-ruled 2026-09-17) reverts
///         `LiquidationRaisedLtv` when post-call D/C > pre-call D/C. A partial
///         sale repays `R(1 - d)` of debt and removes `R(1 + f)` of collateral
///         value, where `f = ramp + liqFee (+ stipend rate)` are the Step-9 fee
///         legs and `d` is the sale discount. The check therefore passes only if
///
///             (1 - d) >= L * (1 + f)
///
///         With the Euler ramp `(L - ref) / L` (LiquidationEngine STEP 2 of
///         `_step9_feeTransfer`) that is
///
///             L <= L* = (1 + ref - d) / (2 + liqFee)
///
///         Above L* no partial sale can commit. It stays that way until the
///         restore-to-borrow-LTV target plus fees exhausts the collateral and
///         the engine reports a FULL close (`exists = false`, STEP 6 skipped).
///         That upper edge is BELOW 100%: `(L - B)(1 + f) >= 1 - B`, with
///         `B = maxLtv - BORROW_LTV_GAP`.
///
///         Every case below runs at ZERO sale discount: the LiqQueue path seizes
///         collateral worth exactly the CDT it consumes at the oracle price
///         (`LiquidationEngine._step4_lqQueue` STEP A; the bid premium is not
///         priced — archaeology H6). So the lockup comes from the fee legs
///         alone.
///
///         Predicted band (Python model of the same steps, `liqFee` = 1%):
///
///           listing                          ref      L* (lower)   full close (upper)
///           no-delay, maxLtv 96%             96%      97.51%       ~99.69%
///           no-delay, maxLtv 88% (bootstrap) 88%      93.53%       ~98.44%
///           delayed, maxLtv 86%, window 4%   89.44%   94.25%       ~98.44%
///
///         and with `liqFee` = 5% (the engine cap) the 96% class has NO partial
///         window: L* = 1.96 / 2.05 = 95.6% < 96%.
///
/// @dev    REAL: `Cdp`, `Collateral`, `Debt`, `LiquidationEngine` (feeExtractor
///         = the Cdp, so fees and seizures are real token transfers), `LiqQueue`,
///         `LiquidationEscrow`. DOUBLES: the price feed (`RW_Oracle`) only.
///         No venue is registered (E = 0). `vm.fee(0)` zeroes the gas stipend.
///         Borrow and liquidation happen at one `block.timestamp`, so no
///         interest accrues and the LTV is exactly the one the price sets.
///
///         Status: PINS CURRENT BEHAVIOUR pending an owner ruling on OQ-12
///         (`docs/OQ12-MONOTONE-CHECK-LOCKUP-BAND.md`). If the ruling changes
///         the fee schedule or STEP 6, the `_LockedOut` cases are expected to
///         flip — that flip is the fail-first evidence for the fix.
contract MonotoneCheckLockupBandTest is RealWiringFixture {
    // ---- listings ---------------------------------------------------
    /// @dev No-delay class at the 96% cap (the launch USD collateral once its
    ///      Disco pool is covered — DeployFullSystem.s.sol SUSDS_MAX_LTV note).
    bytes32 internal constant USD96 = bytes32("USD96");
    /// @dev No-delay class at its 88% bootstrap `temp_ltv` (sUSDS at launch).
    bytes32 internal constant USD88 = bytes32("USD88");
    /// @dev Delayed class: 86% max LTV, 4% window ⇒ immediate threshold 89.44%.
    bytes32 internal constant DLY86 = bytes32("DLY86");

    // ---- actors -----------------------------------------------------
    /// @dev Holds zero collateral at setUp, so its balance IS the caller fee.
    address internal constant KEEPER = address(0x4EE9);
    address internal constant PROTO = address(0x9F0E);
    address internal constant BIDDER = address(0x5555);

    uint256 internal constant COLLAT = 10_000e18;
    uint256 internal constant BORROW_96 = 9_000e18; // 90% at $1 (< 93% borrow LTV)
    uint256 internal constant BORROW_LOW = 8_000e18; // 80% at $1 (< 85% / 83% borrow LTV)
    uint256 internal constant BID_DEPTH = 50_000e18;

    LiqQueue internal queue;
    LiquidationEscrow internal esc;
    mapping(bytes32 => MembraneToken) internal tok;

    function setUp() public override {
        super.setUp();
        // Gas stipend = STIPEND_REF_VALUE * basefee / STIPEND_REF_BASEFEE. Pin
        // basefee to 0 so the fee legs are exactly ramp + liqFee.
        vm.fee(0);
        tok[USD96] = _listAsset(USD96, "USD96", 96e16, 0, 96e16);
        tok[USD88] = _listAsset(USD88, "USD88", 88e16, 0, 96e16);
        tok[DLY86] = _listAsset(DLY86, "DLY86", 86e16, 4e16, 0);
        _wireRealEngine();
    }

    // =================================================================
    // 1. The case named in OQ-12: no-delay, maxLtv 96%, liqFee 1%
    // =================================================================

    /// @notice L = 97.8% > L* = 97.51%. Fee legs f = (97.8 - 96)/97.8 + 1%
    ///         = 2.84%, and L(1 + f) = 1.0058 > 1: a zero-discount partial sale
    ///         would leave the position at ~99.2% LTV. STEP 6 refuses it and the
    ///         whole call reverts. Position, keeper, protocol and queue depth
    ///         are all untouched — and the next call at the same price reverts
    ///         identically.
    function test_NoDelay96_L97_8_ZeroDiscount_LockedOut() public {
        _assertLockedOut(USD96, BORROW_96, 978e15);
    }

    /// @notice Control for the case above, same harness: L = 97.0% < L*.
    ///         f = (97.0 - 96)/97.0 + 1% = 2.03%, L(1 + f) = 0.9897 <= 1 ⇒ the
    ///         partial commits and the LTV does not rise.
    function test_NoDelay96_L97_0_ZeroDiscount_PartialCommits() public {
        _assertPartialCommits(USD96, BORROW_96, 970e15);
    }

    /// @notice The lower edge is where the closed form puts it:
    ///         L* = (1 + 0.96) / (2 + 0.01) = 97.512%.
    function test_NoDelay96_LowerEdge_MatchesClosedForm() public {
        _assertPartialCommits(USD96, BORROW_96, 9746e14);
        _assertLockedOut(USD96, BORROW_96, 9756e14);
    }

    /// @notice The upper edge is BELOW 100%. From ~99.69% the restore-to-B
    ///         target plus fees exhausts the collateral, the engine reports a
    ///         full close, `exists = false`, and STEP 6 is skipped. Just under
    ///         it the call still reverts.
    ///         The cost of waiting: at 99.74% the restore-to-B target is
    ///         8,688.3 CDT, the fee legs take 412.7 of the 9,023.5 collateral,
    ///         the queue repays the 8,610.8 left, and 389.2 CDT (4.3% of the
    ///         debt) is bad debt. At 97.5% the same position took a clean
    ///         partial.
    function test_NoDelay96_UpperEdge_FullCloseBelow100() public {
        _assertLockedOut(USD96, BORROW_96, 9964e14);
        _assertFullClose(USD96, BORROW_96, 9974e14, 3892e17);
    }

    // =================================================================
    // 2. The other two figures in OQ-12
    // =================================================================

    /// @notice No-delay at the 88% bootstrap LTV: L* = 1.88 / 2.01 = 93.53%.
    function test_NoDelay88_LowerEdge_MatchesClosedForm() public {
        _assertPartialCommits(USD88, BORROW_LOW, 9348e14);
        _assertLockedOut(USD88, BORROW_LOW, 9358e14);
    }

    /// @notice Delayed class, Immediate outcome above the threshold (no timer):
    ///         the ramp is referenced to T = 0.86 × 1.04 = 89.44%, so
    ///         L* = 1.8944 / 2.01 = 94.25%.
    function test_Delayed86_LowerEdge_MatchesClosedForm() public {
        _assertPartialCommits(DLY86, BORROW_LOW, 9420e14);
        _assertLockedOut(DLY86, BORROW_LOW, 9430e14);
    }

    // =================================================================
    // 3. liqFee inside its own cap removes the 96% window entirely
    // =================================================================

    /// @notice `le.liq_fee` is capped at `MAX_LIQ_FEE_LE` = 5% and moves only
    ///         through the 14d + 2d timelock. Any value above
    ///         1/0.96 - 1 = 4.17% puts L* below the 96% line, so EVERY partial
    ///         liquidation of a 96% position reverts — the first tick past the
    ///         line included. Attacker direction (N10): a governance actor (or a
    ///         mistaken proposal) wants liqFee UP; the CAP that bounds A7 does
    ///         not bound this interaction.
    function test_LiqFeeAtEngineCap_NoPartialWindowAt96() public {
        vm.prank(OWNER);
        engine.requestConfigChange(bytes32("le.liq_fee"), abi.encode(uint256(5e16)));
        skip(MembraneConstants.DEFAULT_TIMELOCK_REQUEST_S + 1); // the ONE time advance in this test
        engine.executeConfigChange(bytes32("le.liq_fee"));
        assertEq(engine.liqFee(), 5e16, "precondition: liqFee at the engine cap");

        _assertLockedOut(USD96, BORROW_96, 9610e14); // 0.1 pp past the line
        _assertLockedOut(USD96, BORROW_96, 970e15); // the 1% control above commits
    }

    // =================================================================
    // assertion helpers
    // =================================================================

    struct Snap {
        uint256 debt;
        uint256 coll;
        uint256 keeper;
        uint256 proto;
        uint256 escrow;
        uint256 bids;
    }

    function _snap(bytes32 denom, uint256 pid) internal view returns (Snap memory s) {
        s.debt = cdp.positionDebt(pid);
        (, uint256[] memory amts,,,,,,,) = cdp.positionCollateral(pid, ALICE);
        s.coll = amts.length == 0 ? 0 : amts[0];
        s.keeper = tok[denom].balanceOf(KEEPER);
        s.proto = tok[denom].balanceOf(PROTO);
        s.escrow = tok[denom].balanceOf(address(esc));
        s.bids = queue.totalBidSupply(denom);
    }

    /// @dev Open a fresh position and move the price so its LTV is `ltv`.
    function _breach(bytes32 denom, uint256 borrow, uint256 ltv) internal returns (uint256 pid, uint256 price) {
        // Open at par: an earlier `_breach` in the same test left the price low.
        oracle.setPrice(denom, 1e18);
        vm.startPrank(ALICE);
        pid = cdp.deposit(0, ALICE, _funds(denom, COLLAT));
        cdp.increaseDebt(pid, denom, borrow);
        vm.stopPrank();
        price = borrow * 1e36 / (COLLAT * ltv);
        oracle.setPrice(denom, price);
    }

    function _ltv(uint256 pid) internal view returns (uint256) {
        return cdp.positionDebt(pid) * 1e18 / cdp.positionCollateralValue(pid);
    }

    /// @dev The lockup: the call reverts `LiquidationRaisedLtv`, nothing moves,
    ///      and a retry at the same price reverts identically.
    function _assertLockedOut(bytes32 denom, uint256 borrow, uint256 ltv) internal {
        (uint256 pid,) = _breach(denom, borrow, ltv);
        Snap memory a = _snap(denom, pid);
        for (uint256 i = 0; i < 2; ++i) {
            vm.prank(KEEPER);
            vm.expectRevert(abi.encodeWithSelector(Cdp.LiquidationRaisedLtv.selector, pid));
            cdp.liquidate(pid, ALICE);
        }
        Snap memory b = _snap(denom, pid);
        assertEq(b.debt, a.debt, "locked out: debt untouched");
        assertEq(b.coll, a.coll, "locked out: collateral untouched");
        assertEq(b.keeper, a.keeper, "locked out: keeper unpaid");
        assertEq(b.proto, a.proto, "locked out: protocol unpaid");
        assertEq(b.escrow, a.escrow, "locked out: nothing seized");
        assertEq(b.bids, a.bids, "locked out: queue depth untouched");
    }

    /// @dev The control: a partial commits at zero discount. Effects, not
    ///      announcements (QA §7.3): balance deltas on every leg.
    function _assertPartialCommits(bytes32 denom, uint256 borrow, uint256 ltv) internal {
        (uint256 pid, uint256 price) = _breach(denom, borrow, ltv);
        uint256 ltvPre = _ltv(pid);
        Snap memory a = _snap(denom, pid);

        vm.prank(KEEPER);
        cdp.liquidate(pid, ALICE);

        Snap memory b = _snap(denom, pid);
        assertGt(b.debt, 0, "partial: position stays open");
        uint256 repaid = a.debt - b.debt;
        assertGt(repaid, 0, "partial: debt repaid");
        assertEq(a.bids - b.bids, repaid, "every repaid CDT came from the queue");

        uint256 keeperFee = b.keeper - a.keeper;
        uint256 protoFee = b.proto - a.proto;
        uint256 sold = b.escrow - a.escrow;
        assertGt(keeperFee, 0, "keeper paid the ramp");
        assertGt(protoFee, 0, "protocol paid liqFee");
        assertEq(a.coll - b.coll, keeperFee + protoFee + sold, "collateral conserved across the three legs");
        // Zero sale discount: the seized collateral is worth the CDT consumed
        // at the oracle price (floored in collateral units, so <= by < 1 unit).
        assertApproxEqAbs(sold * price / 1e18, repaid, 1e6, "sale at par: d = 0");
        assertLe(_ltv(pid), ltvPre, "STEP 6 satisfied: LTV did not rise");
    }

    /// @dev The upper edge: the engine exhausts the collateral and the CDP
    ///      closes the position, so STEP 6 is skipped.
    function _assertFullClose(bytes32 denom, uint256 borrow, uint256 ltv, uint256 expectedBadDebt) internal {
        (uint256 pid,) = _breach(denom, borrow, ltv);
        Snap memory a = _snap(denom, pid);

        vm.prank(KEEPER);
        cdp.liquidate(pid, ALICE);

        assertEq(cdp.positionDebt(pid), 0, "full close: debt retired / written off");
        assertEq(cdp.positionCollateralValue(pid), 0, "full close: no collateral left");
        assertGt(tok[denom].balanceOf(KEEPER) - a.keeper, 0, "keeper paid");
        uint256 repaid = a.bids - queue.totalBidSupply(denom);
        assertApproxEqRel(a.debt - repaid, expectedBadDebt, 1e15, "debt the queue did not cover = bad debt");
    }

    // =================================================================
    // fixture
    // =================================================================

    /// @dev Register a collateral asset on the REAL `Collateral` + `Cdp`.
    ///      Copied from `test/regression/StableRecallCureKeeperPaid.t.sol`.
    function _listAsset(bytes32 denom, string memory sym, uint256 ltv, uint256 window, uint256 cap)
        internal
        returns (MembraneToken token)
    {
        token = new MembraneToken(sym, sym, OWNER);
        oracle.setPrice(denom, 1e18);

        Collateral.AssetParams memory p;
        p.denom = denom;
        p.temp_ltv = ltv;
        p.max_threshold_to_delay = window;
        p.oracle_source = address(oracle);
        p.enabled = true;
        p.max_ltv_cap = cap;

        vm.startPrank(OWNER);
        collateral.addAssetAtInstantiate(p);
        cdp.registerSupplyCap(denom, type(uint128).max);
        cdp.setAssetToken(denom, address(token));
        token.grantRole(token.MINTER_ROLE(), OWNER);
        token.mint(ALICE, 10_000_000e18);
        vm.stopPrank();
        vm.prank(ALICE);
        token.approve(address(cdp), type(uint256).max);
    }

    /// @dev REAL `LiquidationEngine` + `LiqQueue` + `LiquidationEscrow`, wired as
    ///      in `StableRecallCureKeeperPaid._wireRealEngine`. `feeExtractor` is the
    ///      Cdp, so Step 9 fees and the queue seizure are real transfers. One
    ///      premium-0 bid per queue, deep enough that the queue fills every
    ///      target here and the sell wall is never reached.
    function _wireRealEngine() internal {
        esc = new LiquidationEscrow(IERC20(address(cdt)), address(this));
        LiqQueue.Config memory qcfg = LiqQueue.Config({
            positionsContract: address(0),
            osmosisProxyContract: address(0),
            waitingPeriod: 1 days,
            bidAsset: IERC20(address(0)),
            minimumBid: 1_000,
            maximumWaitingBids: 4
        });
        queue = new LiqQueue(OWNER, GOV, IERC20(address(cdt)), qcfg, address(esc));
        esc.setQueue(address(queue));

        bytes32[3] memory denoms = [USD96, USD88, DLY86];
        vm.startPrank(OWNER);
        queue.initialize(address(engine));
        engine.initialize(
            address(cdp), // badDebtSink
            address(0), // debtAuction
            address(cdp), // feeExtractor  <- real fee settlement
            address(queue), // liqQueue
            address(cdp), // positionView
            PROTO, // protocolFeeRecipient
            address(0) // transmuterAssign
        );
        engine.setCdtToken(IERC20(address(cdt)));
        for (uint256 i = 0; i < denoms.length; ++i) {
            queue.addQueue(denoms[i], 3, 1_000_000e18, IERC20(address(tok[denoms[i]])));
            engine.setCollateralToken(denoms[i], IERC20(address(tok[denoms[i]])));
        }
        cdt.grantRole(cdt.BURNER_ROLE(), address(queue));
        cdt.grantRole(cdt.BURNER_ROLE(), address(esc));
        cdt.mint(BIDDER, BID_DEPTH * denoms.length);
        vm.stopPrank();

        vm.startPrank(BIDDER);
        cdt.approve(address(esc), type(uint256).max);
        for (uint256 i = 0; i < denoms.length; ++i) {
            queue.submitBid(denoms[i], 0, BID_DEPTH, address(0));
        }
        vm.stopPrank();
    }
}
