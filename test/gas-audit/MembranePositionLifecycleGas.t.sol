// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Vm} from "forge-std/Vm.sol";

import {RealWiringFixture} from "../RealWiringFixture.sol";
import {CdpInternal} from "../../contracts/lib/CdpInternal.sol";
import {MembraneConstants} from "../../contracts/lib/Constants.sol";
import {CdpRouter} from "../../contracts/periphery/CdpRouter.sol";

/// @notice Minimal view of `Cdp.sol` the pooled-bucket wrapper needs — the
///         exact two-call "collateral in, CDT out" shape (`deposit` +
///         `increaseDebt`), kept as a bare interface so this file never
///         imports the full `Cdp` contract. Twin of `BatchLiquidator.sol`'s
///         `ICdpLiq`.
interface ICdpForLiteVault {
    function deposit(uint256 positionId, address positionOwner, CdpInternal.Fund[] calldata funds)
        external
        returns (uint256 finalPositionId);
    function increaseDebt(uint256 positionId, bytes32 borrowAsset, uint256 amount) external;
}

/// @title  LiteBucketWrapper
/// @notice Gas-measurement stand-in for the "lite bucket" pooled-vault shape
///         from the min-debt design discussion: ONE Cdp position, owned by
///         the wrapper itself, that many users join through instead of each
///         opening their own position. `openBucket` bootstraps the shared
///         position (unmeasured setup, the wrapper's own twin of `_prime()`);
///         `joinAndBorrow` is the measured "collateral in, CDT out" path a
///         user actually takes — user -> wrapper -> Cdp -> user.
/// @dev    Deliberately minimal: no share accounting, no per-user ledger, no
///         access control. It exists ONLY to price the indirection (one more
///         external-call hop, one more ERC20 transfer out) against the same
///         call made directly against Cdp. A real pooled vault would add
///         share-mint/redeem bookkeeping on top of this floor.
contract LiteBucketWrapper {
    ICdpForLiteVault public immutable cdp;
    IERC20 public immutable collateralToken;
    IERC20 public immutable cdt;
    bytes32 public immutable denom;
    uint256 public bucketPositionId;

    constructor(address _cdp, address _collateralToken, address _cdt, bytes32 _denom) {
        cdp = ICdpForLiteVault(_cdp);
        collateralToken = IERC20(_collateralToken);
        cdt = IERC20(_cdt);
        denom = _denom;
        collateralToken.approve(_cdp, type(uint256).max);
    }

    /// @notice One-time bucket bootstrap. NOT part of the measured path —
    ///         call this once before snapshotting `joinAndBorrow`, exactly as
    ///         `MembraneLiquidateGas.t.sol`'s `_prime()` burns a throwaway
    ///         liquidation before its steady-state scenarios.
    function openBucket(uint256 collAmt, uint256 borrowAmt) external {
        require(bucketPositionId == 0, "LiteBucketWrapper: bucket already open");
        collateralToken.transferFrom(msg.sender, address(this), collAmt);
        CdpInternal.Fund[] memory funds = new CdpInternal.Fund[](1);
        funds[0] = CdpInternal.Fund({denom: denom, amount: collAmt});
        bucketPositionId = cdp.deposit(0, address(this), funds);
        if (borrowAmt > 0) {
            cdp.increaseDebt(bucketPositionId, denom, borrowAmt);
            cdt.transfer(msg.sender, borrowAmt);
        }
    }

    /// @notice THE MEASURED PATH. Pulls `collAmt` of collateral from the
    ///         caller, deposits it into the wrapper's single shared bucket
    ///         position, borrows `borrowAmt` of CDT against it (minted to the
    ///         wrapper, since the wrapper is the position owner), then
    ///         forwards the CDT to the caller. Same net effect as a user
    ///         calling `Cdp.deposit` + `Cdp.increaseDebt` directly, plus the
    ///         wrapper's own pull-in/forward-out hop.
    function joinAndBorrow(uint256 collAmt, uint256 borrowAmt) external {
        collateralToken.transferFrom(msg.sender, address(this), collAmt);
        CdpInternal.Fund[] memory funds = new CdpInternal.Fund[](1);
        funds[0] = CdpInternal.Fund({denom: denom, amount: collAmt});
        cdp.deposit(bucketPositionId, address(this), funds);
        if (borrowAmt > 0) {
            cdp.increaseDebt(bucketPositionId, denom, borrowAmt);
            cdt.transfer(msg.sender, borrowAmt);
        }
    }
}

/// @title  MembranePositionLifecycleGas
/// @notice S8 gas-measurement harness for the ORDINARY, non-liquidation Cdp
///         position lifecycle — deposit / open / borrow / repay / withdraw —
///         on the USER side. Twin of `MembraneLiquidateGas.t.sol` (which
///         prices the KEEPER side of a liquidation); this file prices what a
///         borrower pays to join and exit a position today, as input to the
///         "lite bucket" pooled-vault design question: a pooled vault would
///         open ONE Cdp position per LTV bucket, so the marginal cost of a
///         join/exit through that one shared position is a direct design
///         input (see `LiteBucketWrapper` above for that shape).
///
///         REUSE, NOT MODIFICATION. This file does not touch
///         `MembraneLiquidateGas.t.sol` or its scenarios. It reuses only
///         `RealWiringFixture` (the same real Cdp/Collateral/Debt/LtvDisco/
///         Transmuter deployment + wiring `_setupS2steady()` et al. build on)
///         and copies the `_snap` helper verbatim (it is a 6-line wrapper
///         around `vm.snapshotGasLastCall` + `vm.lastCallGas`, not shared
///         library code).
///
///         SCOPE — no liquidation engine, no LiqQueue, no venues. None of
///         `deposit`/`withdraw`/`increaseDebt`/`repay`/`closePosition` touch
///         `LiquidationEngine`, so this suite never wires it beyond what
///         `RealWiringFixture.setUp()` already does for `Cdp.initialize`.
///         Collateral is single-asset WETH-like, price fixed at the
///         fixture's default $2000 (`RealWiringFixture._deployRealSystem`) —
///         no price moves, no delay bands, nothing liquidation-shaped.
///         `Collateral.discoOracle` is left at the fixture's default
///         `address(0)` (unlike the liquidation harness's `setUp` override):
///         none of these actions cross-call `LtvDisco`, they only read
///         `Collateral.currentMaxLTV`'s zero-address fallback
///         (`Collateral.sol:382-384`, returns `temp_ltv` = 80%), so wiring a
///         real Disco would add a cross-call this suite has no reason to
///         price.
///
///         STEADY STATE. `_primeLifecycle()` is this suite's `_prime()`
///         twin, and deliberately does NOT fully unwind: it opens a
///         throwaway position, borrows, then repays only PART of the debt
///         (200 of 1,000 CDT). A full repay would zero
///         `totalBorrowedAgainstAsset[WETH]` / `collateralRateAssurance[WETH]`
///         / the WETH `supplyCaps[...].current` slot back out, which would
///         make the measured scenario's own first write to each of those
///         shared aggregates a zero->nonzero SSTORE again — indistinguishable
///         from a virgin deployment. Leaving 800 CDT of debt and 5 WETH of
///         collateral permanently outstanding in the background keeps every
///         shared aggregate non-zero for the rest of the suite, which is what
///         "steady state" is supposed to mean here: a production Cdp always
///         has SOME other debt outstanding market-wide. Each measured
///         scenario's OWN position is still a fresh id with its own
///         first-touch storage — that part is inherent to opening/using a
///         position and is not something priming can or should hide (mirrors
///         the liquidation harness's own position-level cold reads, which
///         `_prime()` never tries to warm either).
///
///         ACCRUAL. `_setupSteadyPosition()` takes ONE `skip(1 days)` after
///         opening, so `increaseDebt`/`repay`/`closePosition`'s
///         `_accruePosition` step sees real elapsed time — same convention
///         and same via_ir single-warp-per-test-body caveat as
///         `MembraneLiquidateGas.t.sol` (`_skipAccrual`).
///
///         debtMinimum TRAP: `RealWiringFixture` sets `cp.debtMinimum = 1`
///         (test/RealWiringFixture.sol:222), NOT the 2,000 CDT
///         `LiquidationEngine.liqDebtMinimum` the liquidation suite pins.
///         `Cdp.debtMinimum` is the floor `repay`/`closePosition` enforce on
///         REMAINING debt after a partial repay — at 1 wei-of-CDT it never
///         binds here. A pooled-vault design should NOT assume this: a real
///         deployment's `Cdp.debtMinimum` will be far higher, and a bucket
///         position's aggregate debt sitting near that floor after a large
///         exit is a real constraint this harness does not exercise.
///
///         supply cap: `RealWiringFixture` registers WETH's supply cap at
///         `type(uint128).max` (`RealWiringFixture.sol:312`) — never binds.
///
///         DAILY QUOTA TRAP: `Debt.mintBorrow` (Debt.sol:339-366) caps new
///         minting within a day-window at `_windowQuota()` = 10%
///         (`borrow_limit_pct = 1e17` — `RealWiringFixture`'s `Debt`
///         constructor arg) of `cdt_minted` AS OF THE WINDOW'S START
///         (Debt.sol:597-612), with a genesis carve-out (quota = `debt_cap`,
///         effectively unbounded) ONLY while that window opened with
///         `cdt_minted == 0`. Rolling the window (any mint after
///         `skip(1 days)`) once `cdt_minted` is non-zero collapses the quota
///         to 10% of the (still tiny, primer-sized) prior total — a 5,000 CDT
///         open+borrow against an 800 CDT primed system reverted
///         `DailyQuotaExceeded(5000e18, 80e18)` the first time this suite was
///         run with a stray `skip(1 days)` before the position existed. Fix:
///         never `skip()` between `_primeLifecycle()` and a scenario's FIRST
///         borrow in the same test — every scenario here either borrows in
///         the same (genesis-carve-out) window `_primeLifecycle()` opened, or
///         borrows small increments against an already-large `cdt_minted`
///         from a prior borrow in the SAME test. A pooled "lite bucket"
///         vault bootstrapping a large first-day balance faces this exact
///         cap in production — the quota is a real constraint on how fast a
///         new bucket can onboard debt, not a test artifact.
///
///         Run:
///           ATTR_SUFFIX=-isolate-S8 forge test \
///             --match-path test/gas-audit/MembranePositionLifecycleGas.t.sol \
///             --skip CuratorAprRate.t.sol --isolate -vv
contract MembranePositionLifecycleGasTest is RealWiringFixture {
    /// @dev Throwaway background borrower — opens/borrows/PART-repays once
    ///      per test so shared aggregates are non-zero before the measured
    ///      call, and is never touched again. Distinct from every other actor
    ///      below so its balances never accidentally warm an address the
    ///      measured call itself would otherwise touch cold.
    address internal constant PRIMER = address(0xD001);
    /// @dev Owns the steady-state position most scenarios measure against.
    address internal constant STEADY_OWNER = address(0xD002);
    /// @dev A brand-new user opening their first-ever position (deposit-only).
    address internal constant JOINER = address(0xD003);
    /// @dev A brand-new user for the raw 2-call open+borrow comparison.
    address internal constant JOINER2 = address(0xD004);
    /// @dev Opens the `LiteBucketWrapper`'s shared bucket (unmeasured).
    address internal constant BUCKET_OPENER = address(0xD005);
    /// @dev Opens a position through `CdpRouter` in ONE tx (the measured
    ///      "cheapest single-call open+deposit+borrow" path).
    address internal constant ROUTER_JOINER = address(0xD006);
    /// @dev Joins the `LiteBucketWrapper`'s bucket — the measured indirection
    ///      scenario.
    address internal constant WRAP_JOINER = address(0xD007);

    CdpRouter internal router;
    LiteBucketWrapper internal wrapper;

    function setUp() public virtual override {
        super.setUp();
    }

    // =================================================================
    // measurement (copied verbatim from MembraneLiquidateGas.t.sol's
    // `_snap` — see the contract-level note; not shared library code)
    // =================================================================

    function _snap(string memory name) internal {
        vm.snapshotGasLastCall("membrane", name);
        Vm.Gas memory g = vm.lastCallGas();
        int64 refund = g.gasRefunded;
        vm.snapshotValue("membrane", string.concat(name, "__refund"), refund > 0 ? uint256(uint64(refund)) : 0);
    }

    // =================================================================
    // wiring / priming
    // =================================================================

    /// @dev Mint WETH/CDT to `who` and set both approvals to `cdp`. OWNER
    ///      holds `MINTER_ROLE` on both tokens per `RealWiringFixture`.
    function _fundActor(address who, uint256 wethAmt, uint256 cdtAmt) internal {
        vm.startPrank(OWNER);
        if (wethAmt > 0) wethToken.mint(who, wethAmt);
        if (cdtAmt > 0) cdt.mint(who, cdtAmt);
        vm.stopPrank();
        vm.startPrank(who);
        wethToken.approve(address(cdp), type(uint256).max);
        cdt.approve(address(cdp), type(uint256).max);
        vm.stopPrank();
    }

    /// @dev STEADY STATE. See the contract-level STEADY STATE note: this
    ///      PARTIALLY repays so `totalBorrowedAgainstAsset[WETH]`,
    ///      `collateralRateAssurance[WETH]` and the WETH supply-cap `current`
    ///      slot stay non-zero for every scenario that runs after it.
    function _primeLifecycle() internal {
        _fundActor(PRIMER, 20e18, 0);
        vm.startPrank(PRIMER);
        uint256 pid = cdp.deposit(0, PRIMER, _funds(WETH, 5e18));
        cdp.increaseDebt(pid, WETH, 1_000e18);
        cdp.repay(pid, PRIMER, 200e18, WETH); // partial — 800 CDT / 5 WETH stay outstanding forever
        vm.stopPrank();
    }

    /// @dev The standing position most scenarios measure a marginal action
    ///      against: 10 WETH ($20,000 @ the fixture's $2000 WETH price)
    ///      backing 5,000 CDT (25% LTV; max LTV is 80% with no delay band in
    ///      play since price never moves in this suite). ONE `skip(1 days)`
    ///      so `_accruePosition` runs against real elapsed time.
    function _setupSteadyPosition() internal returns (uint256 pid) {
        _primeLifecycle();
        _fundActor(STEADY_OWNER, 50e18, 10_000e18); // extra CDT covers accrued interest on repay/close
        vm.startPrank(STEADY_OWNER);
        pid = cdp.deposit(0, STEADY_OWNER, _funds(WETH, 10e18));
        cdp.increaseDebt(pid, WETH, 5_000e18);
        vm.stopPrank();
        skip(1 days);
    }

    // =================================================================
    // S8 scenarios
    // =================================================================

    /// S8_deposit_existingPosition — add collateral to an existing position.
    /// `deposit` does not call `_accruePosition` (it never touches debt), so
    /// this is the pure collateral-merge + rate-alignment + solvency path.
    function test_S8_deposit_existingPosition() public {
        uint256 pid = _setupSteadyPosition();

        vm.prank(STEADY_OWNER);
        cdp.deposit(pid, STEADY_OWNER, _funds(WETH, 1e18));
        _snap("S8_deposit_existingPosition");
    }

    /// S8_openPosition_depositOnly — a brand-new position, collateral only,
    /// no debt. Every position-level slot is first-touch (inherent to
    /// "opening a position", not something priming should hide).
    function test_S8_openPosition_depositOnly() public {
        _primeLifecycle();
        _fundActor(JOINER, 20e18, 0);
        skip(1 days);

        vm.prank(JOINER);
        cdp.deposit(0, JOINER, _funds(WETH, 10e18));
        _snap("S8_openPosition_depositOnly");
    }

    /// S8_borrow_existingPosition — mint 100 CDT against existing collateral
    /// on the steady position (well inside the 80% max LTV / ~76% borrow LTV
    /// at 25% starting LTV).
    function test_S8_borrow_existingPosition() public {
        uint256 pid = _setupSteadyPosition();

        vm.prank(STEADY_OWNER);
        cdp.increaseDebt(pid, WETH, 100e18);
        _snap("S8_borrow_existingPosition");
    }

    /// S8_open_deposit_borrow_oneTx — the cheapest ONE-TX "collateral in, CDT
    /// out" path. Cdp itself has NO multicall / no combined
    /// open+deposit+borrow entrypoint (checked: `deposit`, `withdraw`,
    /// `increaseDebt` x2, `repay`, `closePosition` are the only user-facing
    /// mutators — grep of `contracts/Cdp.sol` for `function multicall`/
    /// `openPosition` finds nothing). The protocol DOES ship a periphery
    /// contract that bundles it, `contracts/periphery/CdpRouter.sol`'s
    /// `depositAndBorrow`: pulls collateral, deposits into a position OWNED
    /// BY THE CALLER (not the router), then borrows — CDT is minted straight
    /// to the caller by Cdp (`increaseDebt`'s `mintTo = p.owner`), so the
    /// router never custodies it. That is measured here as the ONE-tx path.
    /// The raw 2-call sum (no router) is measured separately in
    /// `test_S8_open_deposit_borrow_twoCalls` for comparison — see
    /// S8-LIFECYCLE.md for which is reported where.
    /// @dev Router use requires one-time, UNMEASURED consent
    ///      (`setPositionOperator`) and a WETH allowance to the router —
    ///      exactly the steady-state precondition a real integrator pays
    ///      once, not per join.
    function test_S8_open_deposit_borrow_oneTx() public {
        _primeLifecycle();
        router = new CdpRouter(address(cdp), address(cdt), address(0xA110CA7012)); // Q89 merge: curator-line ctor takes the allocator; unused on this path
        _fundActor(ROUTER_JOINER, 20e18, 0);

        vm.prank(ROUTER_JOINER);
        cdp.setPositionOperator(address(router), true); // one-time consent, unmeasured
        vm.prank(ROUTER_JOINER);
        wethToken.approve(address(router), type(uint256).max); // unmeasured allowance
        // NO skip() here: the position doesn't exist yet, so there is no
        // prior elapsed time for `_accruePosition` to price, and rolling the
        // daily borrow-window (Debt.sol:344-351) before this call would cap
        // the quota at 10% of the still-small primed `cdt_minted` — see the
        // DAILY QUOTA TRAP note below.

        CdpRouter.PermitData[] memory permits = new CdpRouter.PermitData[](0);
        vm.prank(ROUTER_JOINER);
        router.depositAndBorrow(0, _funds(WETH, 10e18), WETH, 5_000e18, permits);
        _snap("S8_open_deposit_borrow_oneTx");
    }

    /// Comparison twin of the above: the SAME open+borrow, as two separate
    /// direct calls against Cdp (no router indirection). Snapshotted as two
    /// keys so the markdown can report `deposit + borrow` summed against the
    /// router's single-tx number.
    function test_S8_open_deposit_borrow_twoCalls() public {
        _primeLifecycle();
        _fundActor(JOINER2, 20e18, 0);
        // NO skip() — see the matching note on test_S8_open_deposit_borrow_oneTx.

        vm.prank(JOINER2);
        uint256 pid = cdp.deposit(0, JOINER2, _funds(WETH, 10e18));
        _snap("S8_open_deposit_borrow_twoCalls_deposit");

        vm.prank(JOINER2);
        cdp.increaseDebt(pid, WETH, 5_000e18);
        _snap("S8_open_deposit_borrow_twoCalls_borrow");
    }

    /// S8_repay_partial — repay 50 CDT of the steady position's 5,000 CDT
    /// (+ 1 day accrued interest) debt.
    function test_S8_repay_partial() public {
        uint256 pid = _setupSteadyPosition();

        vm.prank(STEADY_OWNER);
        cdp.repay(pid, STEADY_OWNER, 50e18, WETH);
        _snap("S8_repay_partial");
    }

    /// S8_repay_full_withdraw_all — repay everything and withdraw all
    /// collateral in ONE tx via `Cdp.closePosition(pid, 1e18, borrowAsset)`
    /// (100% close): STEP 2 pulls+burns the full debt, STEP 6 pays out 100%
    /// of every collateral entry pro-rata — this IS the combined repay+
    /// withdraw entrypoint, no separate `repay`+`withdraw` calls needed.
    function test_S8_repay_full_withdraw_all() public {
        uint256 pid = _setupSteadyPosition();
        assertGt(cdp.positionDebt(pid), 0, "S8 close: must have debt to close against");

        vm.prank(STEADY_OWNER);
        cdp.closePosition(pid, MembraneConstants.DECIMAL_FRACTIONAL, WETH);
        _snap("S8_repay_full_withdraw_all");

        assertEq(cdp.positionDebt(pid), 0, "S8 close: debt must be zero after 100% close");
    }

    /// S8_wrapper_open_borrow — the SAME "collateral in, CDT out" increment
    /// as `S8_deposit_existingPosition` (1 WETH) + `S8_borrow_existingPosition`
    /// (100 CDT), but routed user -> `LiteBucketWrapper` -> Cdp -> user
    /// instead of straight to Cdp — the pooled-vault join shape. The delta
    /// against the direct two-call sum is the indirection's extra cost:
    /// `transferFrom` pulling collateral into the wrapper, the wrapper's own
    /// `deposit`/`increaseDebt` calls into Cdp, and the CDT `transfer`
    /// forwarding the borrowed CDT back out to the joining user (since
    /// `increaseDebt` mints to the position OWNER, which is the wrapper, not
    /// the joiner).
    function test_S8_wrapper_open_borrow() public {
        _primeLifecycle();
        wrapper = new LiteBucketWrapper(address(cdp), address(wethToken), address(cdt), WETH);

        _fundActor(BUCKET_OPENER, 20e18, 0);
        vm.prank(BUCKET_OPENER);
        wethToken.approve(address(wrapper), type(uint256).max);
        vm.prank(BUCKET_OPENER);
        wrapper.openBucket(10e18, 5_000e18); // unmeasured bucket bootstrap, mirrors _prime()

        _fundActor(WRAP_JOINER, 5e18, 0);
        vm.prank(WRAP_JOINER);
        wethToken.approve(address(wrapper), type(uint256).max);
        skip(1 days);

        vm.prank(WRAP_JOINER);
        wrapper.joinAndBorrow(1e18, 100e18);
        _snap("S8_wrapper_open_borrow");
    }

    /// NOT one of the 7 required S8 scenarios — an auxiliary control for
    /// `S8_wrapper_open_borrow`'s "extra cost of indirection" claim.
    /// `S8_wrapper_open_borrow` (one tx) is cheaper than
    /// `S8_deposit_existingPosition + S8_borrow_existingPosition` (two txs,
    /// two 21k intrinsics under `--isolate`) — but that comparison is
    /// confounded by tx count, not indirection. This scenario holds tx count
    /// fixed at one: the SAME actor, SAME existing position, SAME 1 WETH / 100
    /// CDT increment, routed through `CdpRouter.depositAndBorrow` (a
    /// USER-OWNED-position indirection) in ONE tx instead of the wrapper's
    /// WRAPPER-OWNED-position indirection. The delta between this and
    /// `S8_wrapper_open_borrow` isolates what the pooled-bucket shape
    /// specifically costs beyond "one more contract hop in a single tx":
    /// namely the wrapper's own CDT `transfer` leg (the router never
    /// custodies CDT at all, since Cdp mints straight to the position owner —
    /// the user in the router's case, but the WRAPPER in the pooled-bucket
    /// case, forcing the extra forwarding transfer).
    function test_S8_router_join_existingPosition_control() public {
        uint256 pid = _setupSteadyPosition();
        router = new CdpRouter(address(cdp), address(cdt), address(0xA110CA7012)); // Q89 merge: curator-line ctor takes the allocator; unused on this path

        vm.prank(STEADY_OWNER);
        cdp.setPositionOperator(address(router), true); // one-time consent, unmeasured
        vm.prank(STEADY_OWNER);
        wethToken.approve(address(router), type(uint256).max); // unmeasured allowance

        CdpRouter.PermitData[] memory permits = new CdpRouter.PermitData[](0);
        vm.prank(STEADY_OWNER);
        router.depositAndBorrow(pid, _funds(WETH, 1e18), WETH, 100e18, permits);
        _snap("S8_router_join_existingPosition_control");
    }
}
