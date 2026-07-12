// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {Cdp, IOracleMin, ITransmuterPegSwap} from "../../contracts/Cdp.sol";
import {CdpInternal} from "../../contracts/lib/CdpInternal.sol";
import {CdpFixedRate} from "../../contracts/lib/CdpFixedRate.sol";
import {Collateral, IDiscoOracle} from "../../contracts/Collateral.sol";
import {Debt} from "../../contracts/Debt.sol";
import {SystemDiscounts} from "../../contracts/SystemDiscounts.sol";
import {MembraneConstants} from "../../contracts/lib/Constants.sol";
import {MembraneToken} from "../../contracts/lib/Tokenfactory.sol";
import {
    IRevDistReserveAbsorber,
    ILtvDiscoQueueAuction,
    ITransmuterJuniorAbsorber,
    ITransmuterSeniorAbsorber,
    ITransmuterTrancheView,
    ILiquidationEngine
} from "../../contracts/interfaces/IPhaseD.sol";
import {V3PoolSelector} from "../../contracts/lib/V3PoolSelector.sol";

contract MockReserveAbsorber is IRevDistReserveAbsorber {
    function absorbFromReserve(uint256) external pure returns (uint256) {
        return 0;
    }

    function absorbFromPendingRevenue(bytes32, uint256) external pure returns (uint256) { return 0; }
    function epochRevenueAccumulation(bytes32) external pure returns (uint256) { return 0; }
    function revenueSplit() external pure returns (uint256, uint256, uint256, uint256) { return (0, 0, 0, 0); }
}

contract MockDiscoQueue is ILtvDiscoQueueAuction {
    mapping(bytes32 => uint256) public comparativeSupply;
    mapping(bytes32 => uint256) public ltvOf;

    function setComparativeSupply(bytes32 a, uint256 v) external {
        comparativeSupply[a] = v;
    }

    function setAvgLtv(bytes32 a, uint256 v) external {
        ltvOf[a] = v;
    }

    function queryAverageLTV(bytes32 a) external view returns (uint256) {
        return ltvOf[a];
    }

    function queueAuction(bytes32, uint256) external pure returns (uint256) {
        return 0;
    }
}

contract MockJunior is ITransmuterJuniorAbsorber, ITransmuterTrancheView {
    mapping(bytes32 => uint256) public stakedFor;

    function setTrancheStaked(bytes32 a, uint256 v) external {
        stakedFor[a] = v;
    }

    function trancheTotalStaked(bytes32 a) external view returns (uint256) {
        return stakedFor[a];
    }

    function absorbFromJunior(bytes32, uint256) external pure returns (uint256) {
        return 0;
    }
}

contract MockSenior is ITransmuterSeniorAbsorber {
    function absorbFromSenior(bytes32, uint256 amount) external pure returns (uint256, uint256) {
        return (0, amount);
    }
}

contract MockEngine is ILiquidationEngine {
    function liquidate(uint256 _mpid, address _mowner, address) external { this.liquidate(_mpid, _mowner); } // Min-2: 3-arg overload
    function liquidate(uint256, address) external {}
}

contract DiscoStub is IDiscoOracle {
    mapping(bytes32 => uint256) public ltvs;

    function setLtv(bytes32 a, uint256 v) external {
        ltvs[a] = v;
    }

    function queryAverageLTV(bytes32 a) external view returns (uint256) {
        return ltvs[a];
    }
}

contract MockOracle is IOracleMin {
    mapping(bytes32 => uint256) public prices;
    mapping(bytes32 => bool) public unsafe;

    function setPrice(bytes32 a, uint256 p) external {
        prices[a] = p;
    }

    function setUnsafe(bytes32 a, bool u) external {
        unsafe[a] = u;
    }

    function getPrice(bytes32 a) external view returns (uint256, uint256) {
        return (prices[a], block.timestamp);
    }

    function isPriceSafe(bytes32 a) external view returns (bool) {
        return !unsafe[a];
    }
}

/// @notice 1:1 CDT→USDC mock. Pulls CDT from caller, sends USDC to recipient.
///         Mirrors the relevant half of the Transmuter swap surface so the
///         CDP's peg-debt path can exercise the post-mint route without
///         standing up the full Transmuter contract.
contract MockTransmuterPegSwap is ITransmuterPegSwap {
    MembraneToken public cdt;
    MembraneToken public usdc;
    uint256 public lastSwapAmount;
    address public lastRecipient;

    constructor(MembraneToken cdt_, MembraneToken usdc_) {
        cdt = cdt_;
        usdc = usdc_;
    }

    function transmute(bool cdtIn, uint256 amount, address recipient)
        external
        returns (uint256 received, uint256 fee)
    {
        require(cdtIn, "only cdtIn supported");
        // Pull CDT from caller.
        cdt.transferFrom(msg.sender, address(this), amount);
        // Send USDC to recipient.
        usdc.mint(recipient, amount);
        lastSwapAmount = amount;
        lastRecipient = recipient;
        return (amount, 0);
    }
}

/// @notice Integration tests for the Stream 3 fixed-rate + peg-debt port.
///         Each test builds a fresh CDP wired to mocks and exercises one
///         end-to-end scenario from the brief.
contract CdpFixedRateIntegrationTest is Test {
    Cdp internal cdp;
    Collateral internal collateral;
    Debt internal debt;
    SystemDiscounts internal sysd;
    MembraneToken internal cdt;
    MembraneToken internal usdc;
    MembraneToken internal atomToken;

    MockReserveAbsorber internal mReserve;
    MockDiscoQueue internal mDisco;
    MockJunior internal mJunior;
    MockSenior internal mSenior;
    MockEngine internal mEngine;
    DiscoStub internal discoStub;
    MockOracle internal mockOracle;
    MockTransmuterPegSwap internal pegSwap;

    address internal constant OWNER = address(0xA11CE);
    address internal constant GOV = address(0xB0B);
    address internal constant ALICE = address(0x1111);
    address internal constant BOB = address(0x2222);
    address internal constant AUCTION_ADDR = address(0xAACC);
    bytes32 internal constant ATOM = bytes32("ATOM");

    function setUp() public {
        // Warp so post-expiry tests can pick `t - 1` without underflow.
        vm.warp(365 days);

        Collateral.AssetParams[] memory genesis = new Collateral.AssetParams[](1);
        genesis[0].denom = ATOM;
        genesis[0].temp_ltv = 7e17;
        genesis[0].max_threshold_to_delay = 95e16;
        genesis[0].oracle_source = address(0xFEED);
        genesis[0].enabled = true;
        genesis[0].onboarding_window_end = 0;

        collateral = new Collateral(OWNER, GOV, genesis);
        discoStub = new DiscoStub();
        discoStub.setLtv(ATOM, 7e17);
        address mockDisco = address(0xD15C0);
        vm.prank(OWNER);
        collateral.initialize(address(discoStub), mockDisco);

        cdt = new MembraneToken("CDT", "CDT", OWNER);
        usdc = new MembraneToken("USDC", "USDC", OWNER);
        atomToken = new MembraneToken("ATOM", "ATOM", OWNER);

        sysd = new SystemDiscounts(OWNER, GOV);

        mockOracle = new MockOracle();
        mockOracle.setPrice(ATOM, 1e18);

        Debt.Basket memory seeded = Debt.Basket({
            // Seed cdt_minted so Debt's daily borrow quota
            // (`minted_at_window_start * borrow_limit_pct / 1e18`) is
            // non-zero. With 100_000 minted and borrow_limit_pct = 10%
            // we get a 10_000 daily quota — plenty for these tests.
            cdt_minted: 100_000e18,
            pending_revenue: 0,
            debt_cap: 1_000_000e18,
            base_interest_rate: 5e16,
            last_accrued: uint64(block.timestamp),
            circuit_breaker: false
        });

        address predictedCdp = vm.computeCreateAddress(address(this), vm.getNonce(address(this)) + 1);
        debt = new Debt(OWNER, GOV, predictedCdp, IERC20(address(cdt)), seeded, 1e17);

        Cdp.ConstructorParams memory cp;
        cp.owner = OWNER;
        cp.governance = GOV;
        cp.collateral = address(collateral);
        cp.debtContract = address(debt);
        cp.systemDiscounts = address(sysd);
        cp.oracle = address(mockOracle);
        cp.liqFee = 5e16;
        cp.affiliateFeeMax = 5e16;
        cp.debtMinimum = 0;
        cp.liquidationStatLimit = 100;
        cp.baseInterestRate = 5e16;
        cp.maxAdaptiveRate = 1e18;
        cdp = new Cdp(cp);

        // Grant roles so Debt can mint CDT and Mock swap can mint USDC.
        vm.startPrank(OWNER);
        cdt.grantRole(cdt.MINTER_ROLE(), address(debt));
        cdt.grantRole(cdt.MINTER_ROLE(), OWNER);
        cdt.grantRole(cdt.BURNER_ROLE(), address(cdp));
        atomToken.grantRole(atomToken.MINTER_ROLE(), OWNER);
        // USDC minted by the swap mock so it can pay the borrower.
        // We grant MINTER_ROLE to the swap mock after it's constructed below.
        debt.initialize(address(0), address(0xDEADBEEF));
        vm.stopPrank();

        pegSwap = new MockTransmuterPegSwap(cdt, usdc);
        vm.startPrank(OWNER);
        usdc.grantRole(usdc.MINTER_ROLE(), address(pegSwap));
        vm.stopPrank();

        mReserve = new MockReserveAbsorber();
        mDisco = new MockDiscoQueue();
        mJunior = new MockJunior();
        mSenior = new MockSenior();
        mEngine = new MockEngine();

        vm.startPrank(OWNER);
        cdp.initialize(
            AUCTION_ADDR,
            address(mEngine),
            address(mDisco),
            address(mockOracle),
            address(mReserve),
            address(mJunior),
            address(mSenior)
        );
        cdp.registerSupplyCap(ATOM, 1_000_000e18);
        cdp.setAssetToken(ATOM, address(atomToken));
        cdp.setTransmuterForPeg(address(pegSwap));
        vm.stopPrank();

        // Fund test users.
        _mintAndApprove(ALICE, 100_000e18);
        _mintAndApprove(BOB, 100_000e18);
    }

    function _mintAndApprove(address user, uint256 amount) internal {
        vm.startPrank(OWNER);
        atomToken.mint(user, amount);
        cdt.mint(user, amount);
        vm.stopPrank();
        vm.startPrank(user);
        atomToken.approve(address(cdp), type(uint256).max);
        cdt.approve(address(cdp), type(uint256).max);
        vm.stopPrank();
    }

    function _funds(bytes32 d, uint256 a) internal pure returns (CdpInternal.Fund[] memory f) {
        f = new CdpInternal.Fund[](1);
        f[0] = CdpInternal.Fund({denom: d, amount: a});
    }

    function _depositAtom(address user, uint256 amount) internal returns (uint256 pid) {
        vm.prank(user);
        pid = cdp.deposit(0, user, _funds(ATOM, amount));
    }

    function _emptySplit() internal pure returns (CdpFixedRate.DebtSplit memory s) {}

    // -----------------------------------------------------------------
    // Scenario 1: peg-debt path mints CDT → swaps to USDC via Transmuter
    // -----------------------------------------------------------------
    function test_PegDebt_MintsCdtThenSwapsToUsdc() public {
        uint256 pid = _depositAtom(ALICE, 1_000e18);

        // Build a peg split: all-variable peg pool.
        CdpFixedRate.DebtSplit memory split;
        split.pegVariable = MembraneConstants.DECIMAL_FRACTIONAL;

        uint256 cdtBefore = cdt.balanceOf(ALICE);
        uint256 usdcBefore = usdc.balanceOf(ALICE);

        vm.prank(ALICE);
        cdp.increaseDebt(pid, ATOM, 100e18, /*pegDebt=*/ true, split);

        // CDT balance unchanged (minted to CDP, swapped at Transmuter).
        assertEq(cdt.balanceOf(ALICE), cdtBefore, "ALICE CDT unchanged");
        // USDC balance increased by 100 (1:1 mock swap).
        assertEq(usdc.balanceOf(ALICE), usdcBefore + 100e18, "ALICE got USDC");

        // peg_rate_segments populated.
        assertEq(cdp.pegRateSegmentsLength(pid), 1, "peg segment created");
        (uint256 amt, , uint64 endT, , ) = cdp.pegRateSegmentAt(pid, 0);
        assertEq(amt, 100e18);
        assertEq(endT, 0, "all-variable peg segment");
    }

    // -----------------------------------------------------------------
    // Scenario 2: 80/20 variable / 1m-fixed split + 15-day accrual.
    // 20% landing exactly at cap — tests both buckets accrue properly.
    // -----------------------------------------------------------------
    function test_RegularSplit_VariableAndFixed_AccruesBoth() public {
        uint256 pid = _depositAtom(ALICE, 1_500e18);
        CdpFixedRate.DebtSplit memory split;
        split.variable = 8e17; // 80%
        split.oneM = 2e17;     // 20% — at cap
        vm.prank(ALICE);
        cdp.increaseDebt(pid, ATOM, 100e18, false, split);

        // Two segments: variable + 1m-fixed.
        ( , , , , , uint256 segLen) = cdp.position(pid);
        assertEq(segLen, 2, "var + 1m fixed");

        // Warp 15 days, accrue, assert pending interest > 0.
        vm.warp(block.timestamp + 15 days);
        uint256[] memory ids = new uint256[](1);
        ids[0] = pid;
        vm.prank(ALICE);
        cdp.accrue(ALICE, ids);
        ( , , uint256 pi, , , ) = cdp.position(pid);
        assertGt(pi, 0, "interest accrued");
    }

    // -----------------------------------------------------------------
    // Scenario 3: rollover on expiry — rate recalculated, endTime extended
    // -----------------------------------------------------------------
    function test_Rollover_RecalculatesAndExtends() public {
        uint256 pid = _depositAtom(ALICE, 1_500e18);
        // [Step 1] Open with variable headroom, then add a 1m fixed
        // segment that lands at 20% cap exactly.
        CdpFixedRate.DebtSplit memory split;
        split.variable = MembraneConstants.DECIMAL_FRACTIONAL;
        vm.prank(ALICE);
        cdp.increaseDebt(pid, ATOM, 400e18, false, split);

        CdpFixedRate.DebtSplit memory fixedAdd;
        fixedAdd.oneM = MembraneConstants.DECIMAL_FRACTIONAL;
        fixedAdd.rolloverFlags = 1 << 0; // regular 1m rollover
        vm.prank(ALICE);
        cdp.increaseDebt(pid, ATOM, 100e18, false, fixedAdd);

        // The 1m fixed segment is at index 1 (variable at 0).
        ( , , uint64 origEnd, , ) = cdp.rateSegmentAt(pid, 1);
        assertGt(origEnd, 0);

        // Warp past expiry + accrue.
        vm.warp(block.timestamp + 31 days);
        uint256[] memory ids = new uint256[](1);
        ids[0] = pid;
        vm.prank(ALICE);
        cdp.accrue(ALICE, ids);

        ( , , uint64 newEnd, uint8 dur, bool ro) = cdp.rateSegmentAt(pid, 1);
        assertGt(newEnd, origEnd, "endTime extended on rollover");
        assertEq(dur, 1, "duration preserved");
        assertEq(ro, true, "rollover flag preserved");
    }

    // -----------------------------------------------------------------
    // Scenario 4: no-rollover on expiry — segment flips to variable
    // -----------------------------------------------------------------
    function test_NoRollover_FlipsToVariable() public {
        uint256 pid = _depositAtom(ALICE, 1_500e18);
        CdpFixedRate.DebtSplit memory split;
        split.variable = MembraneConstants.DECIMAL_FRACTIONAL;
        vm.prank(ALICE);
        cdp.increaseDebt(pid, ATOM, 400e18, false, split);

        CdpFixedRate.DebtSplit memory fixedAdd;
        fixedAdd.oneM = MembraneConstants.DECIMAL_FRACTIONAL;
        // rolloverFlags = 0 ⇒ no rollover
        vm.prank(ALICE);
        cdp.increaseDebt(pid, ATOM, 100e18, false, fixedAdd);

        ( , , uint64 preEnd, , ) = cdp.rateSegmentAt(pid, 1);
        assertGt(preEnd, 0);

        // Bucket counter shows 100 in 1m.
        CdpFixedRate.FixedRateCaps memory caps = cdp.fixedRateCapsView();
        assertEq(caps.oneMonth.amount, 100e18, "pre-flip 1m bucket");

        vm.warp(block.timestamp + 31 days);
        uint256[] memory ids = new uint256[](1);
        ids[0] = pid;
        vm.prank(ALICE);
        cdp.accrue(ALICE, ids);

        ( , , uint64 postEnd, , ) = cdp.rateSegmentAt(pid, 1);
        assertEq(postEnd, 0, "flipped to variable");

        caps = cdp.fixedRateCapsView();
        assertEq(caps.oneMonth.amount, 0, "1m bucket drained on flip");
    }

    // -----------------------------------------------------------------
    // Scenario 5: cap breach at 19.5% → pushing past 20% reverts
    // -----------------------------------------------------------------
    function test_CapBreach_RevertsWhenOverCeiling() public {
        // Position with collateral allowing ~1000 borrow.
        uint256 pid = _depositAtom(ALICE, 1_500e18);
        // First borrow 1000 with 195 (= 19.5%) into 1m fixed bucket.
        // 195 / 1000 = 19.5% ⇒ under 20% cap.
        CdpFixedRate.DebtSplit memory split;
        split.variable = 805e15; // 0.805
        split.oneM = 195e15;     // 0.195
        vm.prank(ALICE);
        cdp.increaseDebt(pid, ATOM, 1000e18, false, split);

        // Next borrow: another 100 all into 1m. After: 195 + 100 = 295 / 1100 = 26.8% > 20%.
        CdpFixedRate.DebtSplit memory split2;
        split2.oneM = MembraneConstants.DECIMAL_FRACTIONAL;
        vm.prank(ALICE);
        vm.expectRevert(Cdp.FixedRateCapExceeded.selector);
        cdp.increaseDebt(pid, ATOM, 100e18, false, split2);
    }

    // -----------------------------------------------------------------
    // Scenario 6: regular + peg share the same cap pool
    // -----------------------------------------------------------------
    function test_RegularPlusPeg_ShareCapPool() public {
        uint256 pid = _depositAtom(ALICE, 1_500e18);

        // Regular 1m at 10% of debt-after.
        CdpFixedRate.DebtSplit memory split;
        split.variable = 9e17;
        split.oneM = 1e17;
        vm.prank(ALICE);
        cdp.increaseDebt(pid, ATOM, 1000e18, false, split);

        // Cap counter shows 100 in 1m bucket.
        CdpFixedRate.FixedRateCaps memory caps = cdp.fixedRateCapsView();
        assertEq(caps.oneMonth.amount, 100e18);

        // Now attempt a peg 1m for 165 (= 15% of new debt-after 1165).
        // Combined 1m = 100 + 165 = 265 / 1165 ≈ 22.7% > 20% ⇒ revert.
        CdpFixedRate.DebtSplit memory pegSplit;
        pegSplit.pegOneM = MembraneConstants.DECIMAL_FRACTIONAL;
        vm.prank(ALICE);
        vm.expectRevert(Cdp.FixedRateCapExceeded.selector);
        cdp.increaseDebt(pid, ATOM, 165e18, true, pegSplit);
    }

    // -----------------------------------------------------------------
    // Scenario 7: peg rate equals regular rate (rates.rs:433-447)
    // -----------------------------------------------------------------
    function test_PegRate_EqualsRegularRate() public {
        // With the acquisition bump at zero, peg and regular variable rates
        // mirror each other. (The protocol seeds a 2% bump by default, so we
        // explicitly clear it for this no-bump scenario.)
        vm.prank(OWNER);
        cdp.requestConfigChange(bytes32("cdp.acquisition_bump_rate"), abi.encode(uint256(0)));
        skip(MembraneConstants.DEFAULT_TIMELOCK_REQUEST_S + 1);
        cdp.executeConfigChange(bytes32("cdp.acquisition_bump_rate"));

        // Open two positions. One borrows regular variable; one borrows peg variable.
        // After accrual the variable rate on both segments should be equal.
        uint256 pidR = _depositAtom(ALICE, 1_000e18);
        uint256 pidP = _depositAtom(BOB, 1_000e18);

        CdpFixedRate.DebtSplit memory s;
        s.variable = MembraneConstants.DECIMAL_FRACTIONAL;
        vm.prank(ALICE);
        cdp.increaseDebt(pidR, ATOM, 100e18, false, s);

        CdpFixedRate.DebtSplit memory sp;
        sp.pegVariable = MembraneConstants.DECIMAL_FRACTIONAL;
        vm.prank(BOB);
        cdp.increaseDebt(pidP, ATOM, 100e18, true, sp);

        ( , uint256 rR, , , ) = cdp.rateSegmentAt(pidR, 0);
        ( , uint256 rP, , , ) = cdp.pegRateSegmentAt(pidP, 0);
        assertEq(rR, rP, "peg variable rate mirrors regular variable rate");
    }

    /// @notice The acquisition bump must apply to PEG (USDC) debt ONLY.
    ///         With a non-zero bump active and identical ATOM collateral,
    ///         the peg variable rate must EXCEED the regular variable rate.
    ///         If the bump leaked onto regular debt the two rates would be
    ///         equal (both bumped); peg-only is the only configuration where
    ///         rP > rR. Mirrors the corrected Rust (rates.rs:413-448).
    function test_AcquisitionBump_PegDebtOnly() public {
        // Enable a 10% acquisition bump via the timelocked config flow.
        vm.prank(OWNER);
        cdp.requestConfigChange(bytes32("cdp.acquisition_bump_rate"), abi.encode(uint256(1e17)));
        skip(MembraneConstants.DEFAULT_TIMELOCK_REQUEST_S + 1);
        cdp.executeConfigChange(bytes32("cdp.acquisition_bump_rate"));

        uint256 pidR = _depositAtom(ALICE, 1_000e18);
        uint256 pidP = _depositAtom(BOB, 1_000e18);

        CdpFixedRate.DebtSplit memory s;
        s.variable = MembraneConstants.DECIMAL_FRACTIONAL;
        vm.prank(ALICE);
        cdp.increaseDebt(pidR, ATOM, 100e18, false, s);

        CdpFixedRate.DebtSplit memory sp;
        sp.pegVariable = MembraneConstants.DECIMAL_FRACTIONAL;
        vm.prank(BOB);
        cdp.increaseDebt(pidP, ATOM, 100e18, true, sp);

        ( , uint256 rR, , , ) = cdp.rateSegmentAt(pidR, 0);
        ( , uint256 rP, , , ) = cdp.pegRateSegmentAt(pidP, 0);
        assertGt(rP, rR, "acquisition bump must apply to peg debt only");
    }

    // -----------------------------------------------------------------
    // Scenario 8: mutual exclusion enforcement
    // -----------------------------------------------------------------
    function test_PegDebt_RegularSplitMixed_Reverts() public {
        uint256 pid = _depositAtom(ALICE, 1_000e18);
        CdpFixedRate.DebtSplit memory split;
        // pegDebt=true with a non-zero regular share ⇒ revert.
        split.variable = MembraneConstants.DECIMAL_FRACTIONAL;
        vm.prank(ALICE);
        vm.expectRevert(Cdp.PegDebtMutualExclusion.selector);
        cdp.increaseDebt(pid, ATOM, 100e18, true, split);
    }

    function test_NonPeg_WithPegSplit_Reverts() public {
        uint256 pid = _depositAtom(ALICE, 1_000e18);
        CdpFixedRate.DebtSplit memory split;
        split.pegVariable = MembraneConstants.DECIMAL_FRACTIONAL;
        vm.prank(ALICE);
        vm.expectRevert(Cdp.PegDebtMutualExclusion.selector);
        cdp.increaseDebt(pid, ATOM, 100e18, false, split);
    }

    function test_PegDebt_WithoutTransmuter_Reverts() public {
        // Tear down the transmuter wiring.
        vm.prank(OWNER);
        cdp.setTransmuterForPeg(address(0));

        uint256 pid = _depositAtom(ALICE, 1_000e18);
        CdpFixedRate.DebtSplit memory split;
        split.pegVariable = MembraneConstants.DECIMAL_FRACTIONAL;
        vm.prank(ALICE);
        vm.expectRevert(Cdp.TransmuterNotWired.selector);
        cdp.increaseDebt(pid, ATOM, 100e18, true, split);
    }

    // -----------------------------------------------------------------
    // Backward-compat: legacy 3-arg increaseDebt still works.
    // -----------------------------------------------------------------
    function test_LegacyIncreaseDebt_StillWorks() public {
        uint256 pid = _depositAtom(ALICE, 1_000e18);
        vm.prank(ALICE);
        cdp.increaseDebt(pid, ATOM, 100e18);
        assertEq(cdp.creditMinted(), 100e18);
        // No peg segments; one regular segment.
        ( , , , , , uint256 segLen) = cdp.position(pid);
        assertEq(segLen, 1);
        assertEq(cdp.pegRateSegmentsLength(pid), 0);
    }

    // -----------------------------------------------------------------
    // Boundary: at-cap allowance
    // -----------------------------------------------------------------
    function test_Cap_AtCap_Allows() public {
        uint256 pid = _depositAtom(ALICE, 1_500e18);
        // Borrow 1000, all into 1m fixed: 1000 / 1000 = 100% ⇒ way over cap.
        // Instead borrow 1000 split: 800 variable + 200 1m = 200/1000 = 20% ⇒ at cap.
        CdpFixedRate.DebtSplit memory split;
        split.variable = 8e17;
        split.oneM = 2e17;
        vm.prank(ALICE);
        cdp.increaseDebt(pid, ATOM, 1000e18, false, split);
        CdpFixedRate.FixedRateCaps memory caps = cdp.fixedRateCapsView();
        assertEq(caps.oneMonth.amount, 200e18, "1m bucket at cap");
    }
}
