// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {Cdp} from "../../contracts/Cdp.sol";
import {Collateral, IDiscoOracle} from "../../contracts/Collateral.sol";
import {Debt} from "../../contracts/Debt.sol";
import {SystemDiscounts} from "../../contracts/SystemDiscounts.sol";
import {MembraneToken} from "../../contracts/lib/Tokenfactory.sol";
import {
    IRevDistReserveAbsorber,
    ILtvDiscoQueueAuction,
    ITransmuterJuniorAbsorber,
    ITransmuterSeniorAbsorber,
    ILiquidationEngine
} from "../../contracts/interfaces/IPhaseD.sol";

// =====================================================================
// Mock cross-organ contracts mirroring those in test/Cdp.t.sol — kept
// inline so the regression suite is hermetic against fixture refactors
// in the rest of the test tree.
// =====================================================================

contract _MockReserve is IRevDistReserveAbsorber {
    uint256 public absorbedTotal;
    uint256 public capacity;

    function setCapacity(uint256 c) external {
        capacity = c;
    }

    function absorbFromReserve(uint256 amount) external returns (uint256 absorbed) {
        absorbed = amount > capacity ? capacity : amount;
        capacity -= absorbed;
        absorbedTotal += absorbed;
    }

    function absorbFromPendingRevenue(bytes32, uint256) external pure returns (uint256) { return 0; }
    function epochRevenueAccumulation(bytes32) external pure returns (uint256) { return 0; }
    function revenueSplit() external pure returns (uint256, uint256, uint256, uint256) { return (0, 0, 0, 0); }
}

contract _MockDisco is ILtvDiscoQueueAuction {
    uint256 public reservedTotal;
    uint256 public capacity;

    function setCapacity(uint256 c) external {
        capacity = c;
    }

    function queueAuction(bytes32, uint256 residual) external returns (uint256 reservedCdt) {
        reservedCdt = residual > capacity ? capacity : residual;
        capacity -= reservedCdt;
        reservedTotal += reservedCdt;
    }
}

contract _MockJunior is ITransmuterJuniorAbsorber {
    uint256 public absorbedTotal;
    uint256 public capacity;

    function setCapacity(uint256 c) external {
        capacity = c;
    }

    function absorbFromJunior(bytes32, uint256 amount) external returns (uint256 absorbed) {
        absorbed = amount > capacity ? capacity : amount;
        capacity -= absorbed;
        absorbedTotal += absorbed;
    }
}

contract _MockSenior is ITransmuterSeniorAbsorber {
    uint256 public absorbedTotal;
    uint256 public capacity;
    uint256 public residualReturned;

    function setCapacity(uint256 c) external {
        capacity = c;
    }

    function absorbFromSenior(bytes32, uint256 amount) external returns (uint256 absorbed, uint256 residual) {
        absorbed = amount > capacity ? capacity : amount;
        capacity -= absorbed;
        absorbedTotal += absorbed;
        residual = amount - absorbed;
        residualReturned = residual;
    }
}

contract _MockEngine is ILiquidationEngine {
    function hasArmedTimer(address, uint256) external pure returns (bool) {
        return false;
    }

    function clearRecoveredTimer(uint256, address) external pure {}

    /// @dev Q94: this double reports no fill by source, so the CDP's
    ///      "LTV must not increase" check applies to the whole call.
    function lastLiquidationFills() external pure returns (uint256, uint256, uint256) {
        return (0, 0, 0);
    }

    function liquidate(uint256 _mpid, address _mowner, address) external { this.liquidate(_mpid, _mowner); } // Min-2: 3-arg overload
    function liquidate(uint256, address) external pure {}
}

contract _DiscoStub is IDiscoOracle {
    mapping(bytes32 => uint256) public ltvs;

    function setLtv(bytes32 a, uint256 v) external {
        ltvs[a] = v;
    }

    function queryAverageLTV(bytes32 a) external view returns (uint256) {
        return ltvs[a];
    }
}

/// @title  Bug03_ResolvedDeltaTripleCount
/// @notice Regression for the bad-debt-flow `resolved_delta_for` triple-count
///         bug in
///         `specs/quint/compositions/bad_debt_flow.qnt:406-410`.
///         The Quint composition counts a bad-debt unit as "resolved" only on
///         the terminal `Msg_CDP_FulfillBadDebt` leg. Earlier candidate
///         versions of `resolved_delta_for` summed every queue-internal hop
///         (`AssignBadDebt`, `AddBadDebt`, `StartMBRNSale`, `SendMBRNForSale`,
///         `FulfillBadDebt`) — that produced TRIPLE-counting, breaking
///         `inv_bad_debt_conserved_total` because the same unit appeared as
///         resolved at every stage.
///
///         The Solidity port has no message queue: `_absorbBadDebt` is a
///         single synchronous waterfall, so the analogous bug shape is
///         "an internal step incremented its absorbed total more than once
///         per call". The post-fix property is the conservation equation
///         `amountIn == reserve + disco + junior + senior + haircut` — every
///         wei is counted exactly once across the cascade. This test asserts
///         the conservation equation holds for several capacity profiles, the
///         direct counterpart to the Quint composition's
///         `inv_bad_debt_conserved_total`.
///
///         Rust commit hash: not a Rust bug — caught at the Quint composition
///         layer during `bad_debt_flow.qnt` authoring (commit message:
///         "compositions/bad_debt_flow: only count CDP.FulfillBadDebt as
///         resolved").
contract Bug03_ResolvedDeltaTripleCount is Test {
    Cdp internal cdp;
    Collateral internal collateral;
    Debt internal debt;
    SystemDiscounts internal sysd;
    MembraneToken internal cdt;

    _MockReserve internal reserveMock;
    _MockDisco internal discoMock;
    _MockJunior internal juniorMock;
    _MockSenior internal seniorMock;
    _MockEngine internal engineMock;
    _DiscoStub internal discoStub;

    address internal constant OWNER = address(0xA11CE);
    address internal constant GOV = address(0xB0B);
    bytes32 internal constant ATOM = bytes32("ATOM");

    function setUp() public {
        _deployGraph();
    }

    /// @dev Full per-fixture deploy + wire helper. Used by `setUp` for the
    ///      baseline fixture AND re-invoked per loop iteration in
    ///      `test_Conservation_AcrossAllCapacityProfiles` so the one-shot
    ///      `initialize` pattern can be applied to a FRESH contract graph
    ///      each iteration (Phase O Stream 3.A followup).
    function _deployGraph() internal {
        Collateral.AssetParams[] memory genesis = new Collateral.AssetParams[](1);
        genesis[0].denom = ATOM;
        genesis[0].temp_ltv = 7e17;
        genesis[0].max_threshold_to_delay = 95e16;
        genesis[0].oracle_source = address(0xFEED);
        genesis[0].enabled = true;
        genesis[0].onboarding_window_end = 0;

        collateral = new Collateral(OWNER, GOV, genesis);
        discoStub = new _DiscoStub();
        discoStub.setLtv(ATOM, 7e17);
        vm.prank(OWNER);
        collateral.initialize(address(discoStub), address(0));

        cdt = new MembraneToken("Membrane CDT", "CDT", OWNER);
        sysd = new SystemDiscounts(OWNER, GOV);

        Debt.Basket memory seeded = Debt.Basket({
            cdt_minted: 0,
            pending_revenue: 0,
            debt_cap: 1_000_000e18,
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
        cp.oracle = address(0); // bad-debt regression doesn't need price reads
        cp.affiliateFeeMax = 5e16;
        cp.debtMinimum = 0;
        cp.liquidationStatLimit = 100;
        cp.baseInterestRate = 5e16;
        cp.maxAdaptiveRate = 1e18;
        cdp = new Cdp(cp);

        bytes32 minter = cdt.MINTER_ROLE();
        vm.prank(OWNER);
        cdt.grantRole(minter, address(debt));

        reserveMock = new _MockReserve();
        discoMock = new _MockDisco();
        juniorMock = new _MockJunior();
        seniorMock = new _MockSenior();
        engineMock = new _MockEngine();

        vm.startPrank(OWNER);
        // Phase O Stream 3.A — fold cross-organ setters into `initialize`.
        // `liquidationEngine` is `address(this)` so the test contract can
        // call `recordPendingBadDebt` directly. Oracle is a placeholder
        // (this bad-debt regression doesn't need price reads).
        cdp.initialize(
            address(0xA0C7),     // auction (REQUIRED, placeholder)
            address(this),       // liquidationEngine — drives recordPendingBadDebt
            address(discoMock),  // ltvDisco
            address(0xFEED),     // oracle (REQUIRED placeholder)
            address(reserveMock),// revenueDistributor
            address(juniorMock), // transmuterJunior
            address(seniorMock)  // transmuterSenior
        );
        cdp.registerSupplyCap(ATOM, 1_000_000e18);
        vm.stopPrank();
    }

    function _runCascade(uint256 amount) internal {
        cdp.recordPendingBadDebt(ATOM, amount);
    }

    /// @notice Conservation: every wei flows through exactly one absorber.
    ///         If any step double-counted (or the resolved counter
    ///         summed multiple legs) the LHS would exceed the RHS.
    /// @dev    Phase O Stream 3.A followup: under the one-shot `initialize`
    ///         pattern a single `cdp` cannot be rewired across iterations,
    ///         so we redeploy the FULL contract graph
    ///         (cdp + collateral + debt + sysd + 5 mocks + disco stub) at
    ///         the top of each iteration via `_deployGraph`. Each iteration
    ///         is functionally a fresh fixture, matching the original
    ///         per-iter mock-reset semantics under the new init pattern.
    function test_Conservation_AcrossAllCapacityProfiles() public {
        uint256[5] memory totals = [uint256(100), 1_000, 1_000_000, 1, 7];

        for (uint256 i = 0; i < totals.length; ++i) {
            // Redeploy the full graph each iteration so the per-iter
            // mock-reset semantics are preserved. The first iteration
            // re-uses the `setUp`-deployed fixture; subsequent iterations
            // get a fresh `cdp` (and a fresh set of mocks) before the
            // capacity profile is applied.
            if (i > 0) {
                _deployGraph();
            }

            uint256 total = totals[i];
            // Capacities partition `total` across reserve/disco/junior/senior;
            // the residual that exceeds the four becomes the haircut. We
            // intentionally split unevenly so each step does some work.
            uint256 reserveCap = total / 5;
            uint256 discoCap = total / 5;
            uint256 juniorCap = total / 5;
            uint256 seniorCap = total / 5;
            reserveMock.setCapacity(reserveCap);
            discoMock.setCapacity(discoCap);
            juniorMock.setCapacity(juniorCap);
            seniorMock.setCapacity(seniorCap);

            _runCascade(total);

            uint256 sum = reserveMock.absorbedTotal()
                + discoMock.reservedTotal()
                + juniorMock.absorbedTotal()
                + seniorMock.absorbedTotal()
                + seniorMock.residualReturned();
            assertEq(sum, total, "Bug #3: absorbed sum overshoot indicates double/triple-count");
        }
    }

    /// @notice Belt-and-braces — drive the cascade with reserve fully covering
    ///         the debt; only ONE step should record a non-zero absorption,
    ///         not multiple. The triple-count bug would have set every
    ///         downstream tracker to a non-zero value too.
    function test_NoLeakageWhenReserveCoversFully() public {
        reserveMock.setCapacity(500);
        _runCascade(500);
        assertEq(reserveMock.absorbedTotal(), 500);
        assertEq(discoMock.reservedTotal(), 0);
        assertEq(juniorMock.absorbedTotal(), 0);
        assertEq(seniorMock.absorbedTotal(), 0);
        assertEq(seniorMock.residualReturned(), 0);
    }
}
