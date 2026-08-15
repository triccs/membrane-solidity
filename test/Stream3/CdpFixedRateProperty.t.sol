// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test, StdInvariant} from "forge-std/Test.sol";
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

// Mock stubs (kept minimal so they don't pollute the call surface)
contract _Reserve is IRevDistReserveAbsorber {
    function absorbFromReserve(uint256) external pure returns (uint256) { return 0; }
    function absorbFromPendingRevenue(bytes32, uint256) external pure returns (uint256) { return 0; }
    function epochRevenueAccumulation(bytes32) external pure returns (uint256) { return 0; }
    function revenueSplit() external pure returns (uint256, uint256, uint256, uint256) { return (0, 0, 0, 0); }
}
contract _Disco is ILtvDiscoQueueAuction {
    function queueAuction(bytes32, uint256) external pure returns (uint256) { return 0; }
}
contract _Junior is ITransmuterJuniorAbsorber, ITransmuterTrancheView {
    function absorbFromJunior(bytes32, uint256) external pure returns (uint256) { return 0; }
    function trancheTotalStaked(bytes32) external pure returns (uint256) { return 0; }
}
contract _Senior is ITransmuterSeniorAbsorber {
    function absorbFromSenior(bytes32, uint256 a) external pure returns (uint256, uint256) {
        return (0, a);
    }
}
contract _Engine is ILiquidationEngine {
    function hasArmedTimer(address, uint256) external pure returns (bool) {
        return false;
    }

    function clearRecoveredTimer(uint256, address) external pure {}

    function liquidate(uint256 _mpid, address _mowner, address) external { this.liquidate(_mpid, _mowner); } // Min-2: 3-arg overload
    function liquidate(uint256, address) external {}
}
contract _DiscoStub is IDiscoOracle {
    function queryAverageLTV(bytes32) external pure returns (uint256) { return 7e17; }
}
contract _Oracle is IOracleMin {
    function getPrice(bytes32) external view returns (uint256, uint256) {
        return (1e18, block.timestamp);
    }
    function isPriceSafe(bytes32) external pure returns (bool) { return true; }
}

contract _PegSwap is ITransmuterPegSwap {
    MembraneToken public cdt;
    MembraneToken public usdc;
    constructor(MembraneToken c, MembraneToken u) { cdt = c; usdc = u; }
    function transmute(bool, uint256 a, address r) external returns (uint256, uint256) {
        cdt.transferFrom(msg.sender, address(this), a);
        usdc.mint(r, a);
        return (a, 0);
    }
}

/// @notice Handler that drives stateful invariants. Each user-facing
///         function maps to one "action" on a fixed-size population of
///         positions. The fuzzer combines them across 256×50 sequences.
contract FixedRateHandler is Test {
    Cdp public cdp;
    MembraneToken public atomToken;
    MembraneToken public cdt;
    bytes32 public constant ATOM = bytes32("ATOM");

    address[3] public actors;
    uint256[3] public pids;

    uint256 public touchCount;

    constructor(Cdp cdp_, MembraneToken atomToken_, MembraneToken cdt_, address[3] memory actors_) {
        cdp = cdp_;
        atomToken = atomToken_;
        cdt = cdt_;
        for (uint256 i = 0; i < 3; ++i) actors[i] = actors_[i];
    }

    function _actor(uint256 idx) internal view returns (address) {
        return actors[idx % 3];
    }

    /// @notice Open or top-up a position by depositing ATOM.
    function deposit(uint256 idx, uint256 amount) external {
        amount = bound(amount, 100e18, 1_000e18);
        address user = _actor(idx);
        CdpInternal.Fund[] memory f = new CdpInternal.Fund[](1);
        f[0] = CdpInternal.Fund({denom: ATOM, amount: amount});
        uint256 pidIdx = idx % 3;
        uint256 pid = pids[pidIdx];
        vm.prank(user);
        try cdp.deposit(pid, user, f) returns (uint256 newPid) {
            pids[pidIdx] = newPid;
            touchCount++;
        } catch {}
    }

    /// @notice Borrow with a constrained random split. We bias the
    ///         fractions to favour variable so the cap predicate has
    ///         room to evaluate at-cap / under-cap states.
    function increaseDebtSplit(
        uint256 idx,
        uint256 amount,
        uint256 oneMFrac,
        uint256 threeMFrac,
        uint256 sixMFrac,
        bool pegPath,
        uint8 rollover
    ) external {
        uint256 pidIdx = idx % 3;
        uint256 pid = pids[pidIdx];
        if (pid == 0) return;
        amount = bound(amount, 10e18, 200e18);

        // Bound fractions so they sum to <= 20% (variable gets the rest).
        oneMFrac = bound(oneMFrac, 0, 1e17);
        threeMFrac = bound(threeMFrac, 0, 1e17);
        sixMFrac = bound(sixMFrac, 0, 1e17);
        // Cap so fixed share never exceeds the 20% aggregate.
        uint256 fixedSum = oneMFrac + threeMFrac + sixMFrac;
        if (fixedSum > 2e17) {
            // Re-normalize down.
            oneMFrac = (oneMFrac * 2e17) / fixedSum;
            threeMFrac = (threeMFrac * 2e17) / fixedSum;
            sixMFrac = (sixMFrac * 2e17) / fixedSum;
            fixedSum = oneMFrac + threeMFrac + sixMFrac;
        }
        uint256 variableFrac = MembraneConstants.DECIMAL_FRACTIONAL - fixedSum;

        CdpFixedRate.DebtSplit memory split;
        if (pegPath) {
            split.pegVariable = variableFrac;
            split.pegOneM = oneMFrac;
            split.pegThreeM = threeMFrac;
            split.pegSixM = sixMFrac;
        } else {
            split.variable = variableFrac;
            split.oneM = oneMFrac;
            split.threeM = threeMFrac;
            split.sixM = sixMFrac;
        }
        split.rolloverFlags = rollover;

        address user = _actor(pidIdx);
        vm.prank(user);
        try cdp.increaseDebt(pid, ATOM, amount, pegPath, split) {
            touchCount++;
        } catch {
            // Swallow expected reverts (insolvency, cap, quota, etc.).
        }
    }

    /// @notice Tick interest accrual on one of the tracked positions.
    function accruePosition(uint256 idx, uint256 secondsAhead) external {
        secondsAhead = bound(secondsAhead, 1, 90 days);
        uint256 pidIdx = idx % 3;
        uint256 pid = pids[pidIdx];
        if (pid == 0) return;
        vm.warp(block.timestamp + secondsAhead);
        uint256[] memory ids = new uint256[](1);
        ids[0] = pid;
        address user = _actor(pidIdx);
        vm.prank(user);
        try cdp.accrue(user, ids) {
            touchCount++;
        } catch {}
    }
}

contract CdpFixedRatePropertyTest is StdInvariant, Test {
    Cdp internal cdp;
    Collateral internal collateral;
    Debt internal debt;
    SystemDiscounts internal sysd;
    MembraneToken internal cdt;
    MembraneToken internal usdc;
    MembraneToken internal atomToken;
    _PegSwap internal pegSwap;

    address internal constant OWNER = address(0xA11CE);
    address internal constant GOV = address(0xB0B);
    address internal constant AUCTION_ADDR = address(0xAACC);
    bytes32 internal constant ATOM = bytes32("ATOM");

    FixedRateHandler internal handler;
    address[3] internal ACTORS;

    function setUp() public {
        vm.warp(365 days);
        ACTORS[0] = address(0x1111);
        ACTORS[1] = address(0x2222);
        ACTORS[2] = address(0x3333);

        Collateral.AssetParams[] memory genesis = new Collateral.AssetParams[](1);
        genesis[0].denom = ATOM;
        genesis[0].temp_ltv = 7e17;
        genesis[0].max_threshold_to_delay = 95e16;
        genesis[0].oracle_source = address(0xFEED);
        genesis[0].enabled = true;
        genesis[0].onboarding_window_end = 0;
        collateral = new Collateral(OWNER, GOV, genesis);

        _DiscoStub discoStub_ = new _DiscoStub();
        vm.prank(OWNER);
        collateral.initialize(address(discoStub_), address(0xD15C0));

        cdt = new MembraneToken("CDT", "CDT", OWNER);
        usdc = new MembraneToken("USDC", "USDC", OWNER);
        atomToken = new MembraneToken("ATOM", "ATOM", OWNER);

        sysd = new SystemDiscounts(OWNER, GOV);

        _Oracle oracleC = new _Oracle();

        Debt.Basket memory seeded = Debt.Basket({
            cdt_minted: 100_000e18,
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
        cp.oracle = address(oracleC);
        cp.liqFee = 5e16;
        cp.affiliateFeeMax = 5e16;
        cp.debtMinimum = 0;
        cp.liquidationStatLimit = 100;
        cp.baseInterestRate = 5e16;
        cp.maxAdaptiveRate = 1e18;
        cdp = new Cdp(cp);

        vm.startPrank(OWNER);
        cdt.grantRole(cdt.MINTER_ROLE(), address(debt));
        cdt.grantRole(cdt.MINTER_ROLE(), OWNER);
        cdt.grantRole(cdt.BURNER_ROLE(), address(cdp));
        atomToken.grantRole(atomToken.MINTER_ROLE(), OWNER);
        debt.initialize(address(0), address(0xDEADBEEF));
        vm.stopPrank();

        pegSwap = new _PegSwap(cdt, usdc);
        vm.startPrank(OWNER);
        usdc.grantRole(usdc.MINTER_ROLE(), address(pegSwap));
        vm.stopPrank();

        address engine = address(new _Engine());
        address disco = address(new _Disco());
        address reserve = address(new _Reserve());
        address junior = address(new _Junior());
        address senior = address(new _Senior());

        vm.startPrank(OWNER);
        cdp.initialize(
            AUCTION_ADDR,
            engine,
            disco,
            address(oracleC),
            reserve,
            junior,
            senior
        );
        cdp.registerSupplyCap(ATOM, 10_000_000e18);
        cdp.setAssetToken(ATOM, address(atomToken));
        cdp.setTransmuterForPeg(address(pegSwap));
        vm.stopPrank();

        for (uint256 i = 0; i < 3; ++i) {
            address u = ACTORS[i];
            vm.startPrank(OWNER);
            atomToken.mint(u, 100_000e18);
            cdt.mint(u, 100_000e18);
            vm.stopPrank();
            vm.startPrank(u);
            atomToken.approve(address(cdp), type(uint256).max);
            cdt.approve(address(cdp), type(uint256).max);
            vm.stopPrank();
        }

        handler = new FixedRateHandler(cdp, atomToken, cdt, ACTORS);
        targetContract(address(handler));
    }

    /// @notice Invariant 1: aggregate fixed-rate share never exceeds 20%
    ///         of any tracked position's total debt (with a small epsilon
    ///         for floor-rounding in the cap arithmetic).
    function invariant_fixedRateCapNeverExceeded() public view {
        // We check ON EACH position because the cap predicate in the
        // CDP is per-position (denominator = totalPositionDebt).
        for (uint256 i = 0; i < 3; ++i) {
            uint256 pid = handler.pids(i);
            if (pid == 0) continue;
            (uint256 oneM, uint256 threeM, uint256 sixM) = _positionFixed(pid);
            uint256 fixedSum = oneM + threeM + sixM;
            uint256 total = cdp.positionDebt(pid);
            if (total == 0) {
                assertEq(fixedSum, 0, "no debt yet some fixed share");
                continue;
            }
            // Predicate: fixedSum / total <= 0.20 + eps. Avoid div by
            // multiplying out.
            // Allow 1 wei slack to absorb floor-rounding in the cap
            // formula (caps are computed via mulRatio).
            uint256 ceiling = (2e17 * total) / 1e18;
            assertLe(fixedSum, ceiling + 1, "fixed share over 20%");
        }
    }

    /// @notice Invariant 2: the bucket counters on `fixedRateCaps` never
    ///         exceed the sum of segment.amount across all tracked
    ///         positions. (Equality is the property; we check ≥ here and
    ///         the handler covers monotonic application via
    ///         applyDeltaToCaps.)
    function invariant_segmentAmountConservation() public view {
        uint256 sumOne;
        uint256 sumThree;
        uint256 sumSix;
        for (uint256 i = 0; i < 3; ++i) {
            uint256 pid = handler.pids(i);
            if (pid == 0) continue;
            (uint256 o, uint256 t, uint256 s) = _positionFixed(pid);
            sumOne += o;
            sumThree += t;
            sumSix += s;
        }
        CdpFixedRate.FixedRateCaps memory caps = cdp.fixedRateCapsView();
        assertEq(caps.oneMonth.amount, sumOne, "1m bucket mismatch");
        assertEq(caps.threeMonth.amount, sumThree, "3m bucket mismatch");
        assertEq(caps.sixMonth.amount, sumSix, "6m bucket mismatch");
    }

    /// @notice Invariant 3: cdp.positionDebt never goes below the sum of
    ///         segment amounts (each position is internally consistent).
    function invariant_positionDebtConsistent() public view {
        for (uint256 i = 0; i < 3; ++i) {
            uint256 pid = handler.pids(i);
            if (pid == 0) continue;
            (, , uint256 pi, , , uint256 segLen) = cdp.position(pid);
            uint256 segSum;
            for (uint256 j = 0; j < segLen; ++j) {
                (uint256 amt, , , , ) = cdp.rateSegmentAt(pid, j);
                segSum += amt;
            }
            uint256 pegLen = cdp.pegRateSegmentsLength(pid);
            for (uint256 j = 0; j < pegLen; ++j) {
                (uint256 amt, , , , ) = cdp.pegRateSegmentAt(pid, j);
                segSum += amt;
            }
            uint256 total = cdp.positionDebt(pid);
            assertEq(total, segSum + pi, "debt = pending + segments");
        }
    }

    /// @notice Invariant 4: peg variable rate >= regular variable rate.
    ///         The acquisition bump is applied to PEG debt ONLY and is
    ///         non-negative (rates.rs:413-448), so a peg variable segment's
    ///         stored `rate` is the regular rate plus that bump — never less.
    ///         They are equal exactly when the bump is zero.
    function invariant_pegVariableAtLeastRegularVariable() public view {
        for (uint256 i = 0; i < 3; ++i) {
            uint256 pid = handler.pids(i);
            if (pid == 0) continue;
            // Find tail-variable rates in each pool.
            uint256 regVar = _tailVariableRate(pid, true);
            uint256 pegVar = _tailVariableRate(pid, false);
            // If both pools have variable segments, peg carries the bump.
            if (regVar != 0 && pegVar != 0) {
                assertGe(pegVar, regVar, "peg variable rate >= regular (peg-only bump)");
            }
        }
    }

    function _tailVariableRate(uint256 pid, bool regular) internal view returns (uint256) {
        uint256 len = regular ? _segmentsLen(pid, true) : cdp.pegRateSegmentsLength(pid);
        for (uint256 i = len; i > 0; --i) {
            (uint256 amt, uint256 rate, uint64 end, , ) = regular
                ? cdp.rateSegmentAt(pid, i - 1)
                : cdp.pegRateSegmentAt(pid, i - 1);
            if (amt == 0) continue;
            if (end == 0) return rate; // variable
        }
        return 0;
    }

    function _segmentsLen(uint256 pid, bool regular) internal view returns (uint256) {
        if (!regular) return cdp.pegRateSegmentsLength(pid);
        (, , , , , uint256 segLen) = cdp.position(pid);
        return segLen;
    }

    function _positionFixed(uint256 pid) internal view returns (uint256 oneM, uint256 threeM, uint256 sixM) {
        (, , , , , uint256 segLen) = cdp.position(pid);
        for (uint256 i = 0; i < segLen; ++i) {
            (uint256 amt, , uint64 end, uint8 d, ) = cdp.rateSegmentAt(pid, i);
            if (end == 0) continue;
            if (d == 1) oneM += amt;
            else if (d == 3) threeM += amt;
            else if (d == 6) sixM += amt;
        }
        uint256 pegLen = cdp.pegRateSegmentsLength(pid);
        for (uint256 i = 0; i < pegLen; ++i) {
            (uint256 amt, , uint64 end, uint8 d, ) = cdp.pegRateSegmentAt(pid, i);
            if (end == 0) continue;
            if (d == 1) oneM += amt;
            else if (d == 3) threeM += amt;
            else if (d == 6) sixM += amt;
        }
    }
}
