// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {Cdp, IOracleMin} from "../../contracts/Cdp.sol";
import {CdpInternal} from "../../contracts/lib/CdpInternal.sol";
import {Collateral, IDiscoOracle} from "../../contracts/Collateral.sol";
import {V3PoolSelector} from "../../contracts/lib/V3PoolSelector.sol";
import {Debt} from "../../contracts/Debt.sol";
import {SystemDiscounts} from "../../contracts/SystemDiscounts.sol";
import {MembraneToken} from "../../contracts/lib/Tokenfactory.sol";
import {IDeployableVenue} from "../../contracts/interfaces/IDeployableVenue.sol";
import {ICanonicalVenueSource} from "../../contracts/interfaces/ICarryCoverage.sol";

import {
    ICdpAuctionShortfallHandler,
    IRevDistReserveAbsorber,
    ILtvDiscoQueueAuction,
    ITransmuterJuniorAbsorber,
    ITransmuterSeniorAbsorber,
    ITransmuterTrancheView,
    ILiquidationEngine
} from "../../contracts/interfaces/IPhaseD.sol";

// =====================================================================
// Mock siblings (mirror the conventions from test/Cdp.t.sol so the
// Stream-4 suite can run a real `Cdp` end-to-end without dragging the
// full integration test rig).
// =====================================================================

contract S4MockReserve is IRevDistReserveAbsorber {
    uint256 public capacity;
    function setCapacity(uint256 c) external { capacity = c; }
    function absorbFromReserve(uint256 amount) external returns (uint256 absorbed) {
        absorbed = amount > capacity ? capacity : amount;
        capacity -= absorbed;
    }

    function absorbFromPendingRevenue(bytes32, uint256) external pure returns (uint256) { return 0; }
    function epochRevenueAccumulation(bytes32) external pure returns (uint256) { return 0; }
    function revenueSplit() external pure returns (uint256, uint256, uint256, uint256) { return (0, 0, 0, 0); }
}

contract S4MockDisco is ILtvDiscoQueueAuction {
    uint256 public capacity;
    function setCapacity(uint256 c) external { capacity = c; }
    function queueAuction(bytes32, uint256 residual) external returns (uint256 reservedCdt) {
        reservedCdt = residual > capacity ? capacity : residual;
        capacity -= reservedCdt;
    }
}

contract S4MockJunior is ITransmuterJuniorAbsorber, ITransmuterTrancheView {
    uint256 public capacity;
    mapping(bytes32 => uint256) public stakedFor;
    function setCapacity(uint256 c) external { capacity = c; }
    function trancheTotalStaked(bytes32) external pure returns (uint256) { return 0; }
    function absorbFromJunior(bytes32, uint256 amount) external returns (uint256 absorbed) {
        absorbed = amount > capacity ? capacity : amount;
        capacity -= absorbed;
    }
}

contract S4MockSenior is ITransmuterSeniorAbsorber {
    uint256 public capacity;
    function setCapacity(uint256 c) external { capacity = c; }
    function absorbFromSenior(bytes32, uint256 amount) external returns (uint256 absorbed, uint256 residual) {
        absorbed = amount > capacity ? capacity : amount;
        capacity -= absorbed;
        residual = amount - absorbed;
    }
}

contract S4MockEngine is ILiquidationEngine {
    function hasArmedTimer(address, uint256) external pure returns (bool) {
        return false;
    }

    function clearRecoveredTimer(uint256, address) external pure {}

    address public cdpAddr;
    function setCdp(address c) external { cdpAddr = c; }
    function liquidate(uint256 _mpid, address _mowner, address) external { this.liquidate(_mpid, _mowner); } // Min-2: 3-arg overload
    function liquidate(uint256, address) external {}
}

contract S4DiscoStub is IDiscoOracle {
    mapping(bytes32 => uint256) public ltvs;
    function setLtv(bytes32 a, uint256 v) external { ltvs[a] = v; }
    function queryAverageLTV(bytes32 a) external view returns (uint256) { return ltvs[a]; }
}

contract S4Oracle is IOracleMin {
    mapping(bytes32 => uint256) public prices;
    mapping(bytes32 => bool) public unsafeFlag;
    function setPrice(bytes32 a, uint256 p) external { prices[a] = p; }
    function setUnsafe(bytes32 a, bool u) external { unsafeFlag[a] = u; }
    function getPrice(bytes32 a) external view returns (uint256 price, uint256 timestamp) {
        price = prices[a];
        timestamp = block.timestamp;
    }
    function isPriceSafe(bytes32 a) external view returns (bool) { return !unsafeFlag[a]; }
}

// =====================================================================
// Deployment-vault test doubles.
//
// Each one implements `IDeployableVenue` with a different misbehavior
// so individual test files can wire the exact shape they need:
//
//   - HonestVenue: returns `retrievable`; transfers the requested CDT
//     on `repayUserDebt`; never reverts.
//   - LyingVenue: lies in `actuallyReturned` but transfers a different
//     amount (the protocol must trust balance-delta, not the return).
//   - PartialVenue: transfers `cap` per call regardless of `amount`
//     (mimics a venue with a per-call withdrawal cap).
//   - RevertViewVenue: reverts in `retrievableCdt`.
//   - RevertCallVenue: returns retrievable but reverts in `repayUserDebt`.
//   - SilentVenue: returns retrievable, accepts the call, transfers
//     zero CDT.
//   - GasBurnerVenue: burns N gas in `retrievableCdt`, intended to
//     blow past the 150k view budget.
//   - GasBurnerCallVenue: burns gas in `repayUserDebt`, intended to
//     blow past the 500k call budget.
//   - EmptyVenue: returns zero CDT — legitimate "no funds for this
//     user" scenario; protocol must NOT ban it.
// =====================================================================

contract HonestVenue is IDeployableVenue {
    IERC20 public cdt;
    mapping(address => uint256) public available;

    constructor(IERC20 c) { cdt = c; }
    function fund(address user, uint256 amount) external { available[user] = amount; }
    function retrievableCdt(address user) external view returns (uint256) { return available[user]; }
    function repayUserDebt(address user, uint256 amount) external returns (uint256 actuallyReturned) {
        uint256 cap = available[user];
        uint256 send = amount > cap ? cap : amount;
        available[user] = cap - send;
        cdt.transfer(msg.sender, send);
        return send;
    }
}

contract LyingVenue is IDeployableVenue {
    IERC20 public cdt;
    uint256 public actualTransfer;
    uint256 public reportedReturn;
    mapping(address => uint256) public available;

    constructor(IERC20 c) { cdt = c; }
    function fund(address user, uint256 amount) external { available[user] = amount; }
    function setSplit(uint256 actual, uint256 reported) external {
        actualTransfer = actual;
        reportedReturn = reported;
    }
    function retrievableCdt(address) external view returns (uint256) { return reportedReturn; }
    function repayUserDebt(address, uint256) external returns (uint256) {
        cdt.transfer(msg.sender, actualTransfer);
        return reportedReturn; // lie
    }
}

contract PartialVenue is IDeployableVenue {
    IERC20 public cdt;
    mapping(address => uint256) public available;
    uint256 public perCallCap;

    constructor(IERC20 c) { cdt = c; }
    function fund(address user, uint256 amount) external { available[user] = amount; }
    function setCap(uint256 cap) external { perCallCap = cap; }
    function retrievableCdt(address user) external view returns (uint256) { return available[user]; }
    function repayUserDebt(address user, uint256 amount) external returns (uint256) {
        uint256 maxSend = amount > perCallCap ? perCallCap : amount;
        uint256 cap = available[user];
        uint256 send = maxSend > cap ? cap : maxSend;
        available[user] = cap - send;
        cdt.transfer(msg.sender, send);
        return send;
    }
}

contract RevertViewVenue is IDeployableVenue {
    function retrievableCdt(address) external pure returns (uint256) { revert("bad-view"); }
    function repayUserDebt(address, uint256) external pure returns (uint256) { return 0; }
}

contract RevertCallVenue is IDeployableVenue {
    mapping(address => uint256) public available;
    function fund(address user, uint256 amount) external { available[user] = amount; }
    function retrievableCdt(address user) external view returns (uint256) { return available[user]; }
    function repayUserDebt(address, uint256) external pure returns (uint256) { revert("bad-call"); }
}

contract SilentVenue is IDeployableVenue {
    mapping(address => uint256) public available;
    function fund(address user, uint256 amount) external { available[user] = amount; }
    function retrievableCdt(address user) external view returns (uint256) { return available[user]; }
    function repayUserDebt(address, uint256) external pure returns (uint256) { return 0; }
}

contract GasBurnerVenue is IDeployableVenue {
    function retrievableCdt(address) external view returns (uint256) {
        // Burn until we exceed the 150k view budget. View can't write so
        // we use a tight loop on the call frame.
        uint256 i;
        while (true) {
            unchecked { i += uint256(keccak256(abi.encode(i, block.timestamp))); }
            if (gasleft() < 1_000) revert();
        }
        return 1; // unreachable
    }
    function repayUserDebt(address, uint256) external pure returns (uint256) { return 0; }
}

contract GasBurnerCallVenue is IDeployableVenue {
    mapping(address => uint256) public available;
    function fund(address user, uint256 amount) external { available[user] = amount; }
    function retrievableCdt(address user) external view returns (uint256) { return available[user]; }
    function repayUserDebt(address, uint256) external returns (uint256) {
        uint256 i;
        while (true) {
            unchecked { i += uint256(keccak256(abi.encode(i, block.timestamp))); }
            if (gasleft() < 1_000) revert();
        }
        return 1; // unreachable
    }
}

contract EmptyVenue is IDeployableVenue {
    function retrievableCdt(address) external pure returns (uint256) { return 0; }
    function repayUserDebt(address, uint256) external pure returns (uint256) { return 0; }
}

// =====================================================================
// Test fixture base class
// =====================================================================

/// @dev CS-3 containment (docs/CS3-CONTAINMENT-DESIGN.md ruling C1).
///      `Cdp.registerDeploymentVenue` STEP 4b HARD-REVERTS
///      `VenueNotCoverageEligible` unless `deploymentVaultFactory.canonicalVenue(v)`
///      is true, and an UNWIRED factory fails closed. The Stream-4 battery is
///      about registration/deregistration bookkeeping and engine-only recall
///      sinks — the eligibility predicate itself is orthogonal to every
///      assertion here and is tested in `test/CS3Containment.t.sol`. So the
///      fixture wires an always-eligible source and the original intents are
///      preserved verbatim.
///
///      Note this changes NOTHING about accrual in these suites: the Stream-4
///      venues (`HonestVenue` etc.) do not implement `ICarryCoverage`, so
///      `Cdp._positionCoverage`'s gas-capped `coverageOf` probe reverts and
///      contributes zero coverage exactly as before.
contract S4CanonicalSource is ICanonicalVenueSource {
    bool public allEligible = true;
    mapping(address => bool) public denied;

    function setAllEligible(bool ok) external { allEligible = ok; }
    function setDenied(address v, bool d) external { denied[v] = d; }

    function isFactoryVault(address) external pure returns (bool) { return true; }

    function canonicalVenue(address vault) external view returns (bool) {
        return allEligible && !denied[vault];
    }
}

abstract contract Stream4Fixture is Test {
    Cdp internal cdp;
    Collateral internal collateral;
    Debt internal debt;
    SystemDiscounts internal sysd;
    MembraneToken internal cdt;
    MembraneToken internal atomToken;

    S4MockReserve internal mReserve;
    S4MockDisco internal mDisco;
    S4MockJunior internal mJunior;
    S4MockSenior internal mSenior;
    S4MockEngine internal mEngine;
    S4DiscoStub internal discoStub;
    S4Oracle internal oracle;
    S4CanonicalSource internal canonicalSource;

    address internal constant OWNER = address(0xA11CE);
    address internal constant GOV = address(0xB0B);
    address internal constant ALICE = address(0x1111);
    address internal constant BOB = address(0x2222);
    address internal constant AUCTION_ADDR = address(0xAACC);

    bytes32 internal constant ATOM = bytes32("ATOM");

    function setUp() public virtual {
        Collateral.AssetParams[] memory genesis = new Collateral.AssetParams[](1);
        genesis[0].denom = ATOM;
        genesis[0].temp_ltv = 7e17;
        genesis[0].max_threshold_to_delay = 95e16;
        genesis[0].oracle_source = address(0xFEED);
        genesis[0].enabled = true;
        genesis[0].onboarding_window_end = 0;
        collateral = new Collateral(OWNER, GOV, genesis);

        discoStub = new S4DiscoStub();
        discoStub.setLtv(ATOM, 7e17);
        address mockDisco = address(0xD15C0);
        vm.prank(OWNER);
        collateral.initialize(address(discoStub), mockDisco);

        cdt = new MembraneToken("Membrane CDT", "CDT", OWNER);
        atomToken = new MembraneToken("ATOM", "ATOM", OWNER);

        sysd = new SystemDiscounts(OWNER, GOV);

        oracle = new S4Oracle();
        oracle.setPrice(ATOM, 1e18);

        Debt.Basket memory seeded = Debt.Basket({
            cdt_minted: 100_000e18,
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
        cp.oracle = address(oracle);
        cp.liqFee = 5e16;
        cp.affiliateFeeMax = 5e16;
        cp.debtMinimum = 0;
        cp.liquidationStatLimit = 100;
        cp.baseInterestRate = 5e16;
        cp.maxAdaptiveRate = 1e18;
        cdp = new Cdp(cp);
        require(address(cdp) == predictedCdp, "predict mismatch");

        bytes32 minterRole = cdt.MINTER_ROLE();
        bytes32 burnerRole = cdt.BURNER_ROLE();
        vm.startPrank(OWNER);
        cdt.grantRole(minterRole, address(debt));
        cdt.grantRole(minterRole, OWNER);
        cdt.grantRole(burnerRole, address(cdp));
        atomToken.grantRole(atomToken.MINTER_ROLE(), OWNER);
        debt.initialize(address(0), address(0xDEADBEEF));
        vm.stopPrank();

        mReserve = new S4MockReserve();
        mDisco = new S4MockDisco();
        mJunior = new S4MockJunior();
        mSenior = new S4MockSenior();
        mEngine = new S4MockEngine();
        mEngine.setCdp(address(cdp));

        vm.startPrank(OWNER);
        cdp.initialize(
            AUCTION_ADDR,
            address(mEngine),
            address(mDisco),
            address(oracle),
            address(mReserve),
            address(mJunior),
            address(mSenior)
        );
        cdp.registerSupplyCap(ATOM, 1_000_000e18);
        cdp.setAssetToken(ATOM, address(atomToken));
        vm.stopPrank();

        _wireCanonicalSource();

        _mintAndApprove(ALICE, 10_000e18);
        _mintAndApprove(BOB, 10_000e18);
    }

    /// @dev CS-3 STEP 4b: `registerDeploymentVenue` is gated on venue
    ///      coverage-eligibility and an UNWIRED factory fails CLOSED, so this
    ///      base must always wire something. `Cdp.setDeploymentVaultFactory` is
    ///      SET-ONCE, hence the `virtual` hook — a derived fixture that needs
    ///      the REAL `DeploymentVaultFactory` (e.g. `test/CS3Fixture.sol`)
    ///      overrides this instead of double-wiring.
    function _wireCanonicalSource() internal virtual {
        canonicalSource = new S4CanonicalSource();
        vm.prank(OWNER);
        cdp.setDeploymentVaultFactory(address(canonicalSource));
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

    function _openPositionWithDebt(address user, uint256 collat, uint256 debtAmount)
        internal
        returns (uint256 pid)
    {
        vm.prank(user);
        pid = cdp.deposit(0, user, _funds(ATOM, collat));
        if (debtAmount > 0) {
            vm.prank(user);
            cdp.increaseDebt(pid, ATOM, debtAmount);
        }
    }

    function _fundVenueWithCdt(address venue, uint256 amount) internal {
        vm.prank(OWNER);
        cdt.mint(venue, amount);
    }
}
