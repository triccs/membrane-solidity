// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {Cdp, IOracleMin} from "../contracts/Cdp.sol";
import {PointsSystem} from "../contracts/PointsSystem.sol";
import {CdpInternal} from "../contracts/lib/CdpInternal.sol";
import {Collateral, IDiscoOracle} from "../contracts/Collateral.sol";
import {V3PoolSelector} from "../contracts/lib/V3PoolSelector.sol";
import {Debt} from "../contracts/Debt.sol";
import {SystemDiscounts} from "../contracts/SystemDiscounts.sol";
import {MembraneAccessControl} from "../contracts/lib/AccessControl.sol";
import {MembraneConstants} from "../contracts/lib/Constants.sol";
import {MembraneDeploymentDefaults} from "../contracts/lib/DeploymentDefaults.sol";
import {MembraneToken} from "../contracts/lib/Tokenfactory.sol";
import {
    ICdpAuctionShortfallHandler,
    IRevDistReserveAbsorber,
    ILtvDiscoQueueAuction,
    ITransmuterJuniorAbsorber,
    ITransmuterSeniorAbsorber,
    ITransmuterTrancheView,
    ILiquidationEngine
} from "../contracts/interfaces/IPhaseD.sol";

// =====================================================================
// Mock cross-organ contracts
// =====================================================================

contract MockReserveAbsorber is IRevDistReserveAbsorber {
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

    // The CDP forwards the interest slice of a repayment here and attributes
    // it per collateral denom. A mock missing this selector reverts `repay`
    // itself — which is exactly how the shipped tranche-credit bug hid, so
    // this mock ledgers it rather than no-op'ing.
    mapping(bytes32 => uint256) public recordedRevenue;

    function recordRevenue(bytes32 asset, uint256 amount) external {
        recordedRevenue[asset] += amount;
    }
}

contract MockDiscoQueue is ILtvDiscoQueueAuction {
    uint256 public reservedTotal;
    uint256 public capacity;

    // REMEDIATION (Major-C-1): mock implements ILtvDiscoRateView too so
    // the CDP rate-refresh path (`_refreshAdaptiveRate`) can read a
    // controlled lender tally for assertion tests.
    mapping(bytes32 => uint256) public comparativeSupply;
    mapping(bytes32 => uint256) public ltvOf;

    function setCapacity(uint256 c) external {
        capacity = c;
    }

    function setComparativeSupply(bytes32 asset, uint256 v) external {
        comparativeSupply[asset] = v;
    }

    function setAvgLtv(bytes32 asset, uint256 v) external {
        ltvOf[asset] = v;
    }

    function queryAverageLTV(bytes32 asset) external view returns (uint256) {
        return ltvOf[asset];
    }

    function queueAuction(bytes32, uint256 residual) external returns (uint256 reservedCdt) {
        reservedCdt = residual > capacity ? capacity : residual;
        capacity -= reservedCdt;
        reservedTotal += reservedCdt;
    }
}

/// @notice Mock avoidance-rate source (W1 Stage 3 seam). Drives the CDP
///         adaptive-rate DESTINATION for tests. `shouldRevert` exercises the
///         hard-revert-on-broken-source contract.
contract MockAvoidanceRateSource {
    uint256 public rate;
    bool public shouldRevert;
    /// @dev Q58: `true` by default so legacy tests behave as a source that
    ///      has already discovered a market rate. Launch tests flip it off.
    bool public discovered = true;

    function setRate(uint256 r) external {
        rate = r;
    }

    function setShouldRevert(bool v) external {
        shouldRevert = v;
    }

    function setDiscovered(bool v) external {
        discovered = v;
    }

    function avoidanceRate() external view returns (uint256) {
        require(!shouldRevert, "avoidance source down");
        return rate;
    }

    function avoidanceRateDiscovered() external view returns (bool) {
        require(!shouldRevert, "avoidance source down");
        return discovered;
    }
}

contract MockJunior is ITransmuterJuniorAbsorber, ITransmuterTrancheView {
    uint256 public absorbedTotal;
    uint256 public capacity;

    // Phase O Stream 3.D — drive the live tranche-staked view path.
    // CDP's `_lentIntoTranche` reads from the wired Transmuter via
    // `ITransmuterTrancheView.trancheTotalStaked(asset)`. The legacy
    // `Cdp.setLentIntoTrancheValue(asset, v)` admin shim is gone.
    mapping(bytes32 => uint256) public stakedFor;

    function setCapacity(uint256 c) external {
        capacity = c;
    }

    function setTrancheStaked(bytes32 asset, uint256 staked) external {
        stakedFor[asset] = staked;
    }

    function trancheTotalStaked(bytes32 asset) external view returns (uint256) {
        return stakedFor[asset];
    }

    function absorbFromJunior(bytes32, uint256 amount) external returns (uint256 absorbed) {
        absorbed = amount > capacity ? capacity : amount;
        capacity -= absorbed;
        absorbedTotal += absorbed;
    }
}

contract MockSenior is ITransmuterSeniorAbsorber {
    uint256 public absorbedTotal;
    uint256 public capacity;
    uint256 public residualReturned;
    bool public revertOnAbsorb; // H5: simulate a broken/paused senior absorber

    function setCapacity(uint256 c) external {
        capacity = c;
    }

    function setRevert(bool r) external {
        revertOnAbsorb = r;
    }

    function absorbFromSenior(bytes32, uint256 amount) external returns (uint256 absorbed, uint256 residual) {
        if (revertOnAbsorb) revert("senior absorber down");
        absorbed = amount > capacity ? capacity : amount;
        capacity -= absorbed;
        absorbedTotal += absorbed;
        residual = amount - absorbed;
        residualReturned = residual;
    }
}

contract MockLiquidationEngine is ILiquidationEngine {
    function hasArmedTimer(address, uint256) external pure returns (bool) {
        return false;
    }

    function clearRecoveredTimer(uint256, address) external pure {}

    /// @dev Q94: the fills by source that the CDP reads when a call left a
    ///      higher LTV. Default zeros: no queue fill, so the CDP's "LTV must
    ///      not increase" check applies to the whole call. `armFills` sets them.
    uint256 internal _fQueue;
    uint256 internal _fWallRepaid;
    uint256 internal _fWallSold;

    function armFills(uint256 queueRepaid, uint256 wallRepaid, uint256 wallSoldValue) external {
        _fQueue = queueRepaid;
        _fWallRepaid = wallRepaid;
        _fWallSold = wallSoldValue;
    }

    function lastLiquidationFills() external view returns (uint256, uint256, uint256) {
        return (_fQueue, _fWallRepaid, _fWallSold);
    }

    address public cdpAddr;
    bytes32 public asset;
    uint256 public residualToRecord;
    bytes32[] internal _additionalResidualAssets;
    uint256[] internal _additionalResidualAmounts;

    // F1: optional stashed settlement result. Default `_resultValid == false`
    // → CDP's STEP 4.5 falls back to the legacy full close, so every existing
    // test is unaffected. `armResult` opts a test into the partial/close path.
    bool internal _resultValid;
    uint256 internal _rPid;
    address internal _rOwner;
    uint256 internal _rRepaid;
    bool internal _rFully;
    bytes32[] internal _rDenoms;
    uint256[] internal _rAmounts;

    // Optional Step-1.5 venue-recall simulation: fires `applyVenueRecall` during
    // `liquidate` (as the real engine does), so a test can exercise the
    // recall + partial-settlement double-retire guard. A LIST so a single
    // liquidation can recall from multiple venues (the engine loops).
    uint256[] internal _recallAmts;
    address[] internal _recallVenues;
    uint256 internal _recallPid;

    function setCdp(address c) external {
        cdpAddr = c;
    }

    function armRecall(uint256 pid, address venue, uint256 amt) external {
        _recallPid = pid;
        _recallVenues.push(venue);
        _recallAmts.push(amt);
    }

    function arm(bytes32 a, uint256 r) external {
        asset = a;
        residualToRecord = r;
    }

    function armAdditional(bytes32 a, uint256 r) external {
        _additionalResidualAssets.push(a);
        _additionalResidualAmounts.push(r);
    }

    function armResult(
        uint256 pid,
        address owner_,
        uint256 repaid,
        bool fully,
        bytes32[] memory denoms,
        uint256[] memory amounts
    ) external {
        _resultValid = true;
        _rPid = pid;
        _rOwner = owner_;
        _rRepaid = repaid;
        _rFully = fully;
        _rDenoms = denoms;
        _rAmounts = amounts;
    }

    function liquidate(uint256 _mpid, address _mowner, address) external { this.liquidate(_mpid, _mowner); } // Min-2: 3-arg overload
    function liquidate(uint256, address) external {
        // Step-1.5 venue recall(s) (as the real engine does): drains + retires
        // the recalled principal inside the CDP, and each recall is ALSO included
        // in the `armResult` repaid figure below — the CDP must net them out.
        for (uint256 i = 0; i < _recallAmts.length; ++i) {
            Cdp(cdpAddr).applyVenueRecall(_recallPid, _recallVenues[i], _recallAmts[i]);
        }
        delete _recallAmts;
        delete _recallVenues;
        if (residualToRecord > 0) {
            Cdp(cdpAddr).recordPendingBadDebt(asset, residualToRecord);
            residualToRecord = 0;
        }
        for (uint256 i; i < _additionalResidualAmounts.length; ++i) {
            uint256 residual = _additionalResidualAmounts[i];
            if (residual != 0) Cdp(cdpAddr).recordPendingBadDebt(_additionalResidualAssets[i], residual);
        }
        delete _additionalResidualAssets;
        delete _additionalResidualAmounts;
    }

    function lastLiquidationResult()
        external
        view
        returns (uint256, address, uint256, bool, bool, bool, bytes32[] memory, uint256[] memory)
    {
        // 8-tuple (timer-only seam fix, 2026-08-14): `timerOnly` inserted after
        // `valid`. The mock never exercises the timer-only lane → false. A mock
        // left on the 7-tuple would DECODE-FAIL in Cdp's try → catch → legacy
        // full-close, silently rerouting every armed partial settlement.
        return (_rPid, _rOwner, _rRepaid, _rFully, _resultValid, false, _rDenoms, _rAmounts);
    }
}

/// @dev Minimal real Cdp callback peer used to seed one measured deployment
///      binding. It does not model allocation or shares; those are covered by
///      the CuratorAllocator integration suites.
contract MockRecoveryAllocator {
    Cdp public immutable cdp;
    mapping(address => mapping(address => uint256)) public principalOf;

    constructor(Cdp cdp_) {
        cdp = cdp_;
    }

    function bind(uint256 positionId, address user, address vault, uint256 principal) external {
        principalOf[user][vault] = principal;
        cdp.bindCuratorAllocation(positionId, user, vault, user);
    }
}

/// @dev Fee-on-transfer ERC20: delivers `amount - 2%` on transfer. Used to prove
///      deposit credits the RECEIVED amount, not the nominal one (F4).
contract MockFeeToken is IERC20 {
    string public name = "Fee";
    string public symbol = "FEE";
    uint8 public decimals = 18;
    uint256 public totalSupply;
    uint256 public constant FEE_BPS = 200; // 2%
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    function mint(address to, uint256 a) external {
        balanceOf[to] += a;
        totalSupply += a;
    }

    function approve(address s, uint256 a) external returns (bool) {
        allowance[msg.sender][s] = a;
        emit Approval(msg.sender, s, a);
        return true;
    }

    function transfer(address to, uint256 a) external returns (bool) {
        return _xfer(msg.sender, to, a);
    }

    function transferFrom(address f, address to, uint256 a) external returns (bool) {
        uint256 al = allowance[f][msg.sender];
        if (al != type(uint256).max) allowance[f][msg.sender] = al - a;
        return _xfer(f, to, a);
    }

    function _xfer(address f, address to, uint256 a) internal returns (bool) {
        balanceOf[f] -= a;
        uint256 fee = (a * FEE_BPS) / 10_000;
        balanceOf[to] += a - fee; // fee burned
        emit Transfer(f, to, a - fee);
        return true;
    }
}

/// @dev No-op peg-swap transmuter so peg-debt can be created in tests. The CDP
///      mints CDT to itself and calls transmute; we just acknowledge it.
contract MockTransmuterPegSwap {
    function transmute(bool, uint256 amount, address) external pure returns (uint256, uint256) {
        return (amount, 0);
    }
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

/// @title  MockOracle
/// @notice Mocks the IOracleMin surface. Lets tests pin a price per asset
///         and toggle the price-safe flag — replaces the previous
///         caller-supplied price arrays.
contract MockOracle is IOracleMin {
    mapping(bytes32 => uint256) public prices;
    mapping(bytes32 => bool) public unsafe;

    function setPrice(bytes32 a, uint256 p) external {
        prices[a] = p;
    }

    function setUnsafe(bytes32 a, bool u) external {
        unsafe[a] = u;
    }

    function getPrice(bytes32 asset) external view returns (uint256 price, uint256 timestamp) {
        price = prices[asset];
        timestamp = block.timestamp;
    }

    function isPriceSafe(bytes32 asset) external view returns (bool) {
        return !unsafe[asset];
    }
}

/// @dev Points recorder standing in for the wired PointsSystem. Implements
///      only the two selectors the CDP actually calls: `onDebtAction` (the
///      volatility-window borrower hook, via `_notifyPoints`) and
///      `awardAffiliateFee` (the borrower-affiliate carve on the interest
///      forward). `shouldRevert` exercises the best-effort try/catch: even a
///      reverting points system must never brick a repay or block the payout.
contract MockCdpPoints {
    // awardAffiliateFee recorder
    address public lastAffiliate;
    uint256 public lastAffiliateValue;
    PointsSystem.Class public lastAffiliateClass;
    uint256 public affiliateCalls;
    // onDebtAction recorder
    uint256 public debtActionCalls;
    bool public shouldRevert;

    // Fee-sacrifice election (the payer reads this via a HARD view call at
    // the fee-transfer moment, so the getter must exist on every points mock
    // even in tests that never set a ratio).
    mapping(address => mapping(PointsSystem.Class => uint256)) public sacrificeRatioWad;

    function setSacrifice(address user, PointsSystem.Class class_, uint256 r) external {
        sacrificeRatioWad[user][class_] = r;
    }

    function setShouldRevert(bool v) external {
        shouldRevert = v;
    }

    function awardAffiliateFee(address affiliate, uint256 dollarValue, PointsSystem.Class class_)
        external
    {
        if (shouldRevert) revert("points down");
        lastAffiliate = affiliate;
        lastAffiliateValue = dollarValue;
        lastAffiliateClass = class_;
        affiliateCalls++;
    }

    function onDebtAction(uint256, address, uint256, bytes32[] calldata) external {
        if (shouldRevert) revert("points down");
        debtActionCalls++;
    }
}

// =====================================================================
// Test
// =====================================================================

contract CdpTest is Test {
    Cdp internal cdp;
    Cdp.ConstructorParams internal cp; // built in setUp; reusable by tests deploying a fresh Cdp
    Collateral internal collateral;
    Debt internal debt;
    SystemDiscounts internal sysd;
    MembraneToken internal cdt;
    MembraneToken internal atomToken;
    MembraneToken internal newToken;

    MockReserveAbsorber internal mReserve;
    MockDiscoQueue internal mDisco;
    MockJunior internal mJunior;
    MockSenior internal mSenior;
    MockLiquidationEngine internal mEngine;
    DiscoStub internal discoStub;
    MockOracle internal mockOracle;

    address internal constant OWNER = address(0xA11CE);
    address internal constant GOV = address(0xB0B);
    address internal constant ALICE = address(0x1111);
    address internal constant BOB = address(0x2222);
    address internal constant LIQ = address(0x3333);
    address internal constant AUCTION_ADDR = address(0xAACC);

    bytes32 internal constant ATOM = bytes32("ATOM");
    bytes32 internal constant NEWASSET = bytes32("NEW");

    // `virtual` so decimals-aware suites (SupplyCapDecimals.t.sol) can extend
    // the fixture with non-18-decimal collateral.
    function setUp() public virtual {
        // Genesis collateral (no onboarding window).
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

        // Phase O Stream 3.A — fold setDiscoOracle + setLtvDiscoContract
        // into a single `initialize` call.
        address mockDisco = address(0xD15C0);
        vm.prank(OWNER);
        collateral.initialize(address(discoStub), mockDisco);

        V3PoolSelector.Route memory dummyRoute;
        dummyRoute.pools = new address[](1);
        dummyRoute.fees = new uint24[](1);
        dummyRoute.zeroForOne = new bool[](1);
        dummyRoute.length = 1;
        // Pre-compute window-end OUTSIDE the prank — calling the view
        // would otherwise consume the prank stamp.
        uint64 we = uint64(block.timestamp + collateral.ONBOARDING_WINDOW_DURATION());
        vm.prank(mockDisco);
        // Starting-LTV capped at 40% (`MAX_STARTING_LTV`). Previous tests
        // used 50% — the cap forces the Disco-bootstrap path to a lower
        // value, which is fine for CDP-side assertions that operate
        // through `currentMaxLTV` (those tests still use ATOM = 70%).
        collateral.maybeOnboard(NEWASSET, dummyRoute, 4e17, we);

        cdt = new MembraneToken("Membrane CDT", "CDT", OWNER);
        atomToken = new MembraneToken("ATOM", "ATOM", OWNER);
        newToken = new MembraneToken("NEW", "NEW", OWNER);

        sysd = new SystemDiscounts(OWNER, GOV);

        // Oracle for solvency reads.
        mockOracle = new MockOracle();
        mockOracle.setPrice(ATOM, 1e18);
        mockOracle.setPrice(NEWASSET, 1e18);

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

        // `cp` is the contract-level state var (reusable by tests that deploy a fresh Cdp).
        cp.owner = OWNER;
        cp.governance = GOV;
        cp.collateral = address(collateral);
        cp.debtContract = address(debt);
        cp.systemDiscounts = address(sysd);
        cp.oracle = address(mockOracle);
        cp.affiliateFeeMax = 5e16;
        // 1 wei = effectively no minimum (these tests use small debts). NOTE: 0
        // is now the sentinel for "use MembraneDeploymentDefaults.DEBT_MINIMUM"
        // (~$100) — see test_Constructor_DebtMinimumDefaultsWhenZero.
        cp.debtMinimum = 1;
        cp.liquidationStatLimit = 100;
        cp.baseInterestRate = 5e16;
        cp.maxAdaptiveRate = 1e18;
        cdp = new Cdp(cp);
        require(address(cdp) == predictedCdp, "cdp prediction mismatch");

        bytes32 _minterRole = cdt.MINTER_ROLE();
        bytes32 _burnerRole = cdt.BURNER_ROLE();
        vm.startPrank(OWNER);
        cdt.grantRole(_minterRole, address(debt));
        cdt.grantRole(_minterRole, OWNER); // for test setup minting
        cdt.grantRole(_burnerRole, address(cdp));
        atomToken.grantRole(atomToken.MINTER_ROLE(), OWNER);
        newToken.grantRole(newToken.MINTER_ROLE(), OWNER);
        debt.initialize(address(0), address(0xDEADBEEF));
        vm.stopPrank();

        // Mocks for cascade.
        mReserve = new MockReserveAbsorber();
        mDisco = new MockDiscoQueue();
        mJunior = new MockJunior();
        mSenior = new MockSenior();
        mEngine = new MockLiquidationEngine();
        mEngine.setCdp(address(cdp));

        vm.startPrank(OWNER);
        // Phase O Stream 3.A — one-shot cross-organ wiring.
        cdp.initialize(
            AUCTION_ADDR,           // auction
            address(mEngine),       // liquidationEngine
            address(mDisco),        // ltvDisco
            address(mockOracle),    // oracle (already passed via ConstructorParams; re-wire idempotent)
            address(mReserve),      // revenueDistributor
            address(mJunior),       // transmuterJunior
            address(mSenior)        // transmuterSenior
        );
        cdp.registerSupplyCap(ATOM, 1_000_000e18);
        cdp.registerSupplyCap(NEWASSET, 1_000_000e18);
        cdp.setAssetToken(ATOM, address(atomToken));
        cdp.setAssetToken(NEWASSET, address(newToken));
        vm.stopPrank();

        // Seed user balances + approvals so deposits/repays can pull tokens.
        _mintAndApprove(ALICE, 10_000e18);
        _mintAndApprove(BOB, 10_000e18);
        _mintAndApprove(LIQ, 10_000e18);
    }

    /// @notice Helper: mint collateral and CDT balances to `user` and
    ///         pre-approve the CDP contract. Required so deposit / repay
    ///         tokenfactory pulls succeed.
    function _mintAndApprove(address user, uint256 amount) internal {
        vm.startPrank(OWNER);
        atomToken.mint(user, amount);
        newToken.mint(user, amount);
        cdt.mint(user, amount);
        vm.stopPrank();

        vm.startPrank(user);
        atomToken.approve(address(cdp), type(uint256).max);
        newToken.approve(address(cdp), type(uint256).max);
        cdt.approve(address(cdp), type(uint256).max);
        vm.stopPrank();
    }

    // -----------------------------------------------------------------
    // Helpers
    // -----------------------------------------------------------------

    function _funds(bytes32 d, uint256 a) internal pure returns (CdpInternal.Fund[] memory f) {
        f = new CdpInternal.Fund[](1);
        f[0] = CdpInternal.Fund({denom: d, amount: a});
    }

    function _depositAtom(address user, uint256 amount) internal returns (uint256 pid) {
        vm.prank(user);
        pid = cdp.deposit(0, user, _funds(ATOM, amount));
    }

    function _emptyIds() internal pure returns (uint256[] memory ids) {
        ids = new uint256[](0);
    }

    function _idArr(uint256 pid) internal pure returns (uint256[] memory ids) {
        ids = new uint256[](1);
        ids[0] = pid;
    }

    // -----------------------------------------------------------------
    // Freeze-timer test helpers (post-Stream-3.D-revert).
    //
    // The persistent autonomous-freeze flag was deleted; invariant
    // breaches now revert directly. The `freezeTimer` storage, however,
    // remains in service of the per-asset bad-debt freeze path and the
    // 1-hour post-unfreeze liquidation grace gate. These helpers stamp
    // the timer slot directly so the grace-gate test can exercise the
    // boundary deterministically.
    //
    // Storage slot derivation (Cdp inheritance chain):
    //   slot 0: MembraneAccessControl.owner
    //   slot 1: MembraneAccessControl.governance
    //   slot 2: MembraneAccessControl.pendingOwner + _initialized (packed)
    //   slot 3: MembraneAccessControl.pendingChanges (mapping)
    //   slot 4: Cdp.freezeTimer (FreezeTimer{ uint64 startTime, uint64 endTime })
    // ReentrancyGuard uses an ERC-7201 namespaced slot (does NOT shift the
    // sequential storage slots).
    uint256 internal constant _SLOT_FREEZE_TIMER = 4;

    function _stampFreezeTimerStart() internal {
        vm.store(address(cdp), bytes32(_SLOT_FREEZE_TIMER), bytes32(uint256(block.timestamp)));
    }

    function _stampFreezeTimerEnd() internal {
        // Slot layout: bytes 0..7 startTime (uint64), bytes 8..15 endTime (uint64).
        bytes32 cur = vm.load(address(cdp), bytes32(_SLOT_FREEZE_TIMER));
        uint64 startTime = uint64(uint256(cur));
        uint256 packed = uint256(startTime) | (uint256(uint64(block.timestamp)) << 64);
        vm.store(address(cdp), bytes32(_SLOT_FREEZE_TIMER), bytes32(packed));
    }

    // -----------------------------------------------------------------
    // Constructor
    // -----------------------------------------------------------------

    function test_Constructor_RejectsAffiliateFeeAboveCap() public {
        Cdp.ConstructorParams memory badCp;
        badCp.owner = OWNER;
        badCp.governance = GOV;
        badCp.affiliateFeeMax = MembraneConstants.MAX_AFFILIATE_FEE + 1;
        vm.expectRevert();
        new Cdp(badCp);
    }

    // -----------------------------------------------------------------
    // Deposit
    // -----------------------------------------------------------------

    function test_Deposit_Genesis_HappyPath() public {
        uint256 atomBefore = atomToken.balanceOf(ALICE);
        uint256 pid = _depositAtom(ALICE, 100e18);
        assertEq(pid, 1);
        assertEq(cdp.collateralRateAssurance(ATOM), 100e18);
        // Audit C-2: tokens actually moved from ALICE into CDP.
        assertEq(atomToken.balanceOf(ALICE), atomBefore - 100e18);
        assertEq(atomToken.balanceOf(address(cdp)), 100e18);
    }

    function test_Deposit_RevertEmptyFunds() public {
        vm.prank(ALICE);
        CdpInternal.Fund[] memory empty = new CdpInternal.Fund[](0);
        vm.expectRevert(Cdp.EmptyFunds.selector);
        cdp.deposit(0, ALICE, empty);
    }

    function test_Deposit_RevertZeroAmount() public {
        vm.prank(ALICE);
        vm.expectRevert(Cdp.ZeroAmount.selector);
        cdp.deposit(0, ALICE, _funds(ATOM, 0));
    }

    function test_Deposit_RevertZeroOwner() public {
        vm.prank(ALICE);
        vm.expectRevert(MembraneAccessControl.ZeroAddress.selector);
        cdp.deposit(0, address(0), _funds(ATOM, 100e18));
    }

    // REMEDIATION (Stream 3.D revert): `test_Deposit_RevertWhenFrozen`
    // deleted — the persistent autonomous-freeze flag is gone, so there
    // is no longer a freeze-flag-shaped revert to assert.

    function test_Deposit_AppendsToExistingPosition() public {
        uint256 pid = _depositAtom(ALICE, 50e18);
        vm.prank(ALICE);
        cdp.deposit(pid, ALICE, _funds(ATOM, 30e18));
        (,,,, uint256 collLen,) = cdp.position(pid);
        assertEq(collLen, 1);
        assertEq(cdp.collateralRateAssurance(ATOM), 80e18);
    }

    function test_Deposit_UnknownPositionReverts() public {
        vm.prank(ALICE);
        vm.expectRevert();
        cdp.deposit(99, ALICE, _funds(ATOM, 50e18));
    }

    function test_Deposit_TooManyPositionsReverts() public {
        for (uint256 i = 0; i < 9; ++i) {
            _depositAtom(ALICE, 1e18);
        }
        vm.prank(ALICE);
        vm.expectRevert(Cdp.TooManyPositions.selector);
        cdp.deposit(0, ALICE, _funds(ATOM, 1e18));
    }

    // -----------------------------------------------------------------
    // POC Q41-W2 (owner decision pending — docs/OWNER-DECISIONS-2026-10-29.md §1)
    //
    // These tests assert the CURRENT (defective) behaviour so the suite stays
    // green. They WILL FLIP when the fix lands: whichever option the owner
    // picks, the final `expectRevert(TooManyPositions)` must become a success
    // (or the griefer's deposits must revert). Rewrite them as regressions then.
    // -----------------------------------------------------------------

    /// @notice Q41-W2: a third party opens 9 one-wei positions OWNED BY the
    ///         victim; the victim can never open a position again.
    ///         Attacker direction: the griefer wants `userPositionIds[victim]`
    ///         to reach the cap at the lowest cost — 9 wei of any registered
    ///         collateral plus gas.
    function test_POC_Q41W2_ThirdPartyDustFillsVictimSlots() public {
        uint256 bobBefore = atomToken.balanceOf(BOB);
        for (uint256 i = 0; i < 9; ++i) {
            vm.prank(BOB); // griefer, not the owner and not an operator
            uint256 pid = cdp.deposit(0, ALICE, _funds(ATOM, 1));
            (, address owner_,,,,) = cdp.position(pid);
            assertEq(owner_, ALICE, "position is owned by the victim");
        }
        assertEq(bobBefore - atomToken.balanceOf(BOB), 9, "griefing cost is 9 wei of collateral");
        assertEq(cdp.userPositionIds(ALICE, 8) != 0, true, "all 9 victim slots used");

        // Victim is locked out — now and later.
        vm.prank(ALICE);
        vm.expectRevert(Cdp.TooManyPositions.selector);
        cdp.deposit(0, ALICE, _funds(ATOM, 100e18));

        vm.warp(block.timestamp + 365 days);
        vm.prank(ALICE);
        vm.expectRevert(Cdp.TooManyPositions.selector);
        cdp.deposit(0, ALICE, _funds(ATOM, 100e18));
    }

    /// @notice Q41-W2: the victim cannot self-rescue. Withdrawing the dust to
    ///         zero empties every position, but nothing on master pops
    ///         `userPositionIds` (only write sites: `Cdp.sol` deposit push), so
    ///         the slots stay used. Rust removes an emptied position from the
    ///         owner's list (`positions.rs:519-532`, `:883-891`, new-age-cdp
    ///         c87c2ff) — the Solidity port lacks that step.
    function test_POC_Q41W2_EmptyingPositionsDoesNotFreeSlots() public {
        uint256[] memory pids = new uint256[](9);
        for (uint256 i = 0; i < 9; ++i) {
            vm.prank(BOB);
            pids[i] = cdp.deposit(0, ALICE, _funds(ATOM, 1));
        }
        uint256 aliceBefore = atomToken.balanceOf(ALICE);
        for (uint256 i = 0; i < 9; ++i) {
            vm.prank(ALICE);
            cdp.withdraw(pids[i], _funds(ATOM, 1));
            (,,,, uint256 collLen,) = cdp.position(pids[i]);
            assertEq(collLen, 0, "position emptied");
        }
        assertEq(atomToken.balanceOf(ALICE) - aliceBefore, 9, "victim withdrew all dust");
        assertEq(cdp.userPositionIds(ALICE, 8), pids[8], "slot still occupied after empty");

        vm.prank(ALICE);
        vm.expectRevert(Cdp.TooManyPositions.selector);
        cdp.deposit(0, ALICE, _funds(ATOM, 100e18));
    }

    // -----------------------------------------------------------------
    // IncreaseDebt — happy path + onboarding-window enforcement
    // -----------------------------------------------------------------

    function test_IncreaseDebt_HappyPath_Genesis() public {
        uint256 pid = _depositAtom(ALICE, 100e18);
        vm.prank(ALICE);
        cdp.increaseDebt(pid, ATOM, 50e18);
        assertEq(cdp.creditMinted(), 50e18); // T3: creditMinted() is position-only (nets out the setUp:362 genesis)
        assertEq(cdp.totalBorrowedAgainst(ATOM), 50e18);
    }

    function test_IncreaseDebt_RevertWhenInsolvent() public {
        uint256 pid = _depositAtom(ALICE, 100e18);
        vm.prank(ALICE);
        vm.expectRevert(Cdp.InsolventAfterAction.selector);
        cdp.increaseDebt(pid, ATOM, 200e18);
    }

    function test_IncreaseDebt_BorrowCapDuringOnboarding_Reverts() public {
        vm.prank(ALICE);
        uint256 pid = cdp.deposit(0, ALICE, _funds(NEWASSET, 100e18));
        // No lent_into_tranche → cap is 0; any borrow > 0 reverts.
        vm.prank(ALICE);
        vm.expectRevert();
        cdp.increaseDebt(pid, NEWASSET, 1e18);
    }

    function test_IncreaseDebt_BorrowCapDuringOnboarding_AllowsUnderCap() public {
        vm.prank(ALICE);
        uint256 pid = cdp.deposit(0, ALICE, _funds(NEWASSET, 200e18));
        // Phase O Stream 3.D — drive the live Transmuter tranche-staked
        // view instead of the deleted `setLentIntoTrancheValue` admin shim.
        mJunior.setTrancheStaked(NEWASSET, 50e18);
        vm.prank(ALICE);
        cdp.increaseDebt(pid, NEWASSET, 50e18);
        assertEq(cdp.totalBorrowedAgainst(NEWASSET), 50e18);
    }

    function test_IncreaseDebt_BorrowCapAfterOnboarding_Lifted() public {
        vm.prank(ALICE);
        uint256 pid = cdp.deposit(0, ALICE, _funds(NEWASSET, 200e18));
        vm.warp(block.timestamp + 91 days);
        discoStub.setLtv(NEWASSET, 5e17);
        vm.prank(ALICE);
        cdp.increaseDebt(pid, NEWASSET, 50e18);
        assertEq(cdp.totalBorrowedAgainst(NEWASSET), 50e18);
    }

    function test_IncreaseDebt_RevertZeroAmount() public {
        uint256 pid = _depositAtom(ALICE, 100e18);
        vm.prank(ALICE);
        vm.expectRevert(Cdp.ZeroAmount.selector);
        cdp.increaseDebt(pid, ATOM, 0);
    }

    function test_IncreaseDebt_RevertNotOwner() public {
        uint256 pid = _depositAtom(ALICE, 100e18);
        vm.prank(BOB);
        vm.expectRevert();
        cdp.increaseDebt(pid, ATOM, 50e18);
    }

    function test_IncreaseDebt_RevertPriceUnsafe() public {
        // Parity C-5 — circuit-breaker on every asset.
        uint256 pid = _depositAtom(ALICE, 100e18);
        mockOracle.setUnsafe(ATOM, true);
        vm.prank(ALICE);
        vm.expectRevert();
        cdp.increaseDebt(pid, ATOM, 50e18);
    }

    // -----------------------------------------------------------------
    // REMEDIATION (Major-M-8): rate_segments was unbounded
    //
    // Regression: prior to the fix every `increaseDebt` push'd a new
    // RateSegment even when the computed rate matched the tail entry.
    // At N=2000+ segments the position became un-touchable due to gas.
    // The fix merges into the tail when rates match (mirrors Rust
    // `debt_manager.rs:342-350` variable-segment merge).
    // -----------------------------------------------------------------
    function test_IncreaseDebt_MergesSegmentsAtSameRate() public {
        uint256 pid = _depositAtom(ALICE, 1_000e18);
        vm.startPrank(ALICE);
        for (uint256 i = 0; i < 10; ++i) {
            cdp.increaseDebt(pid, ATOM, 5e18);
        }
        vm.stopPrank();
        (,,,,, uint256 segmentsLen) = cdp.position(pid);
        // All ten borrows at the same rate => one merged segment.
        assertEq(segmentsLen, 1, "tail-merge should keep length at 1");
        // Total debt equals the sum of borrows.
        assertEq(cdp.positionDebt(pid), 50e18);
    }

    // -----------------------------------------------------------------
    // W1 Stage 3 (2026-07-21 — HP-35): the adaptive-rate DESTINATION is
    // now the avoidance-rate seam. The prior test
    // `test_AdaptiveRate_RespondsToDiscoLenderTally` — which asserted the
    // destination tracked Disco's comparativeSupply/queryAverageLTV §4
    // averaging — was DELETED with that destination math. Destination
    // behaviour is now covered by `test_AvoidanceRateSource_*` below.
    // -----------------------------------------------------------------

    // REGRESSION (CDP-rates-smoothing): exponential smoothing dampens
    // immediate destination shocks. Re-based on the avoidance-rate
    // destination (W1 Stage 3): a back-to-back refresh after the wired
    // source jumps should leave the rate close to the prior value; a
    // refresh after a long elapsed period should converge much further
    // toward the destination. Without smoothing the rate would jump in a
    // single block — exploitable by anyone who can briefly spike the source.
    function test_AdaptiveRate_Smoothing_DampensImmediateShock() public {
        // [Step 0] wire a mock avoidance source at the base rate so the
        // destination starts at the established baseline.
        MockAvoidanceRateSource src = new MockAvoidanceRateSource();
        src.setRate(5e16); // == cp.baseInterestRate
        vm.prank(OWNER);
        cdp.setAvoidanceRateSource(address(src));

        // [Step 1] establish a baseline rate snapshot.
        uint256 pid = _depositAtom(ALICE, 1_000e18);
        vm.prank(ALICE);
        cdp.increaseDebt(pid, ATOM, 10e18);
        uint256 baseline = cdp.currentAdaptiveRate();

        // [Step 2] spike the source — destination jumps high.
        src.setRate(5e17); // 10× the baseline

        // [Step 3] immediate re-borrow (sub-second elapsed). Smoothing
        // says: tiny dt ⇒ tiny exponent ⇒ multiplier ≈ 1. Rate should
        // be essentially unchanged.
        uint256 pid2 = _depositAtom(BOB, 1_000e18);
        vm.prank(BOB);
        cdp.increaseDebt(pid2, ATOM, 10e18);
        uint256 immediateRate = cdp.currentAdaptiveRate();

        // Assert tight bound: the immediate refresh must move the rate
        // by less than 1 % of the baseline (i.e., 99% of baseline
        // ≤ immediate ≤ 101% of baseline). This is the smoothing
        // contract: a destination shock cannot flip the rate in one
        // block.
        uint256 lower = (baseline * 99) / 100;
        uint256 upper = (baseline * 101) / 100;
        assertGe(immediateRate, lower, "smoothing: rate dropped too much");
        assertLe(immediateRate, upper, "smoothing: rate jumped too much");

        // [Step 4] warp 30 days forward, refresh again. The rate should
        // have moved noticeably toward the destination.
        vm.warp(block.timestamp + 30 days);
        uint256 pid3 = _depositAtom(LIQ, 1_000e18);
        vm.prank(LIQ);
        cdp.increaseDebt(pid3, ATOM, 10e18);
        uint256 delayedRate = cdp.currentAdaptiveRate();
        assertGt(delayedRate, immediateRate, "smoothing: should converge over time");
    }

    // -----------------------------------------------------------------
    // W1 Stage 3 — avoidance-rate source seam (HP-35 / HP-35b)
    // -----------------------------------------------------------------

    event AvoidanceRateSourceSet(address indexed source);

    // SET-ONCE setter: sets once (emitting the event), rejects a zero arg,
    // and reverts on any second set.
    function test_AvoidanceRateSource_SetOnce() public {
        MockAvoidanceRateSource src = new MockAvoidanceRateSource();
        MockAvoidanceRateSource src2 = new MockAvoidanceRateSource();

        // Zero arg rejected.
        vm.prank(OWNER);
        vm.expectRevert(MembraneAccessControl.ZeroAddress.selector);
        cdp.setAvoidanceRateSource(address(0));

        // First set succeeds and emits the event.
        vm.expectEmit(true, false, false, true, address(cdp));
        emit AvoidanceRateSourceSet(address(src));
        vm.prank(OWNER);
        cdp.setAvoidanceRateSource(address(src));
        assertEq(cdp.avoidanceRateSource(), address(src));

        // Second set reverts SET-ONCE.
        vm.prank(OWNER);
        vm.expectRevert(Cdp.AvoidanceRateSourceAlreadyWired.selector);
        cdp.setAvoidanceRateSource(address(src2));

        // Non-owner cannot set (fresh CDP would revert; here it is already
        // wired, but the auth gate must still fire before the wired check).
        vm.prank(ALICE);
        vm.expectRevert();
        cdp.setAvoidanceRateSource(address(src2));
    }

    // Destination follows the wired source: the rate converges toward the
    // source value under smoothing, and a reverting source HARD-REVERTS the
    // borrow flow (no silent fallback once wired).
    function test_AvoidanceRateSource_DestinationFollowsSourceAndHardReverts() public {
        MockAvoidanceRateSource src = new MockAvoidanceRateSource();
        src.setRate(5e16); // == baseInterestRate, matches the unwired baseline
        vm.prank(OWNER);
        cdp.setAvoidanceRateSource(address(src));

        // Baseline borrow at the seed rate.
        uint256 pid = _depositAtom(ALICE, 1_000e18);
        vm.prank(ALICE);
        cdp.increaseDebt(pid, ATOM, 10e18);
        uint256 baseline = cdp.currentAdaptiveRate();

        // Raise the source, warp so smoothing converges, re-borrow: the
        // rate must move UP toward the source value.
        src.setRate(4e17); // 40%
        vm.warp(block.timestamp + 365 days);
        uint256 pid2 = _depositAtom(BOB, 1_000e18);
        vm.prank(BOB);
        cdp.increaseDebt(pid2, ATOM, 10e18);
        uint256 raised = cdp.currentAdaptiveRate();
        assertGt(raised, baseline, "rate must follow the source upward");
        assertLe(raised, 4e17, "rate cannot exceed the destination");

        // A reverting wired source HARD-REVERTS the borrow flow.
        src.setShouldRevert(true);
        uint256 pid3 = _depositAtom(LIQ, 1_000e18);
        vm.prank(LIQ);
        vm.expectRevert();
        cdp.increaseDebt(pid3, ATOM, 10e18);
    }

    // -----------------------------------------------------------------
    // Q58 (owner 2026-11-09) — adaptive-rate k = 0 semantics + launch anchor
    // -----------------------------------------------------------------

    // REGRESSION (Q58-A, board Q53 "k = 0 mismatch"): the config comment says
    // `cdp.adjustment_speed = 0` disables smoothing and the rate jumps straight
    // to the destination. Pre-fix `adaptiveSmoothRate` STEP 2 FROZE the rate at
    // k = 0, so a governance change that trusted the comment would have pinned
    // the borrow rate forever. Attacker/victim direction: a frozen rate below
    // the market rate subsidises borrowers out of lender yield (rate too LOW);
    // a frozen rate above it overcharges borrowers (rate too HIGH). The test
    // drives the destination BOTH ways and asserts exact equality each time.
    function test_Q58_AdjustmentSpeedZero_JumpsToDestination() public {
        MockAvoidanceRateSource src = new MockAvoidanceRateSource();
        src.setRate(5e16);
        vm.prank(OWNER);
        cdp.setAvoidanceRateSource(address(src));

        uint256 pid = _depositAtom(ALICE, 1_000e18);
        vm.prank(ALICE);
        cdp.increaseDebt(pid, ATOM, 10e18);
        assertEq(cdp.currentAdaptiveRate(), 5e16, "bootstrap at destination");

        _executeAfterTimelock(bytes32("cdp.adjustment_speed"), abi.encode(uint256(0)));

        // Destination UP: k = 0 must land exactly on it in one refresh.
        src.setRate(3e17);
        skip(1 hours);
        vm.prank(ALICE);
        cdp.increaseDebt(pid, ATOM, 1e18);
        assertEq(cdp.currentAdaptiveRate(), 3e17, "k=0: rate == destination (up)");

        // Destination DOWN, same block (dt = 0): still exact, no freeze.
        src.setRate(2e16);
        vm.prank(ALICE);
        cdp.increaseDebt(pid, ATOM, 1e18);
        assertEq(cdp.currentAdaptiveRate(), 2e16, "k=0: rate == destination (down, dt=0)");
    }

    // REGRESSION (Q58-B, board Q53 launch risk): before the source has
    // DISCOVERED a market rate it reports its genesis seed. Pre-fix, the Cdp
    // bootstrapped to that seed and then smoothed toward the first discovered
    // rate at k = 1/yr — 149 days > 100 bp low in the Q53 replay. Post-fix the
    // first refresh after discovery ANCHORS the rate to the discovered value;
    // after that, ordinary smoothing applies (smoothing constants unchanged).
    function test_Q58_FirstDiscoveredRate_AnchorsAdaptiveRate() public {
        MockAvoidanceRateSource src = new MockAvoidanceRateSource();
        src.setRate(1e16); // genesis-like seed
        src.setDiscovered(false);
        vm.prank(OWNER);
        cdp.setAvoidanceRateSource(address(src));

        uint256 pid = _depositAtom(ALICE, 1_000e18);
        vm.prank(ALICE);
        cdp.increaseDebt(pid, ATOM, 10e18);
        assertEq(cdp.currentAdaptiveRate(), 1e16, "pre-discovery: follows the seed");

        // Discovery: the source now reports a real market rate of 2.7 %.
        skip(7 days);
        src.setRate(27e15);
        src.setDiscovered(true);
        vm.prank(ALICE);
        cdp.increaseDebt(pid, ATOM, 1e18);
        assertEq(cdp.currentAdaptiveRate(), 27e15, "first discovered rate anchors exactly");

        // After the anchor, smoothing is unchanged: a later jump is damped.
        skip(1 days);
        src.setRate(1e17);
        vm.prank(ALICE);
        cdp.increaseDebt(pid, ATOM, 1e18);
        uint256 r = cdp.currentAdaptiveRate();
        assertGt(r, 27e15, "smoothing still moves toward destination");
        assertLt(r, 1e17, "smoothing still damps after the anchor (k unchanged)");
    }

    // REGRESSION (Q58-B, unwired start): the Cdp may accrue on the config
    // fallback (`baseInterestRate`, 5 %) before the source is wired. The first
    // refresh after the wired source has discovered a rate must anchor to it,
    // not smooth from the 5 % fallback.
    function test_Q58_FallbackThenWiredDiscoveredSource_Anchors() public {
        uint256 pid = _depositAtom(ALICE, 1_000e18);
        vm.prank(ALICE);
        cdp.increaseDebt(pid, ATOM, 10e18);
        assertEq(cdp.currentAdaptiveRate(), 5e16, "unwired: config fallback");

        MockAvoidanceRateSource src = new MockAvoidanceRateSource();
        src.setRate(2e16); // discovered = true by default
        vm.prank(OWNER);
        cdp.setAvoidanceRateSource(address(src));

        skip(1 days);
        vm.prank(ALICE);
        cdp.increaseDebt(pid, ATOM, 1e18);
        assertEq(cdp.currentAdaptiveRate(), 2e16, "anchors to the discovered rate");
    }

    // CLASS DETECTOR (Q58, N1 artifact 2): every documented branch of
    // `adaptiveSmoothRate` holds for ALL inputs, not one hand-picked case.
    //  (a) k = 0  => result == clamp(destination)        (the Q58-A class)
    //  (b) result always within [min, max]
    //  (c) result never overshoots the destination (within clamps)
    //  (d) k > 0, dt = 0, prior > 0 => result == clamp(prior)
    function testFuzz_Q58_AdaptiveSmoothRate_DocumentedBranches(
        uint96 cur,
        uint96 dest,
        uint32 dt,
        uint96 lo,
        uint96 hiRaw,
        uint64 speed
    ) public pure {
        uint256 hi = uint256(hiRaw) < uint256(lo) ? uint256(lo) : uint256(hiRaw);
        uint256 cDest = dest < lo ? lo : (dest > hi ? hi : dest);

        uint256 r0 = CdpInternal.adaptiveSmoothRate(cur, dest, dt, lo, hi, 0);
        assertEq(r0, cDest, "k=0 must jump to the clamped destination");

        uint256 r = CdpInternal.adaptiveSmoothRate(cur, dest, dt, lo, hi, speed);
        assertGe(r, lo, "below min clamp");
        assertLe(r, hi, "above max clamp");
        if (cur != 0 && speed != 0) {
            uint256 cCur = cur < lo ? lo : (cur > hi ? hi : cur);
            if (dt == 0) {
                assertEq(r, cCur, "k>0, dt=0: no movement");
            } else if (dest >= cur) {
                assertLe(r, cDest < cCur ? cCur : cDest, "overshoot upward");
            } else {
                assertGe(r, cDest > cCur ? cCur : cDest, "overshoot downward");
            }
        }
    }

    // NOTE (2026-07-21, Stage 2 removal): the CPC under-peg rate-bump
    // test (`test_AdaptiveRate_CpcOracle_BumpsRateOnBelowPeg`) was removed
    // along with the `applyCreditPriceController` surface and the
    // `cdp.cpc_multiplier` / `cdp.cpc_margin_of_error` config fields.

    // REGRESSION (CDP-rates-cpc-oracle): when the oracle is unset OR
    // marks the price unsafe, the controller MUST fall back to the
    // governance `creditPriceSnapshot`. Verifies fallback path doesn't
    // revert and produces the expected behavior.
    function test_AdaptiveRate_CpcOracle_FallsBackToSnapshot() public {
        // No `setCdtDenom` call — oracle path disabled. CPC default
        // multiplier = 0 means controller is a no-op regardless, but we
        // still exercise the fallback branch.
        vm.prank(OWNER);
        cdp.setCreditPrice(95e16); // 0.95
        uint256 pid = _depositAtom(ALICE, 1_000e18);
        vm.prank(ALICE);
        cdp.increaseDebt(pid, ATOM, 10e18);
        // The mere fact that the borrow succeeds is the assertion:
        // _creditPriceForController must NOT revert when cdtDenom is
        // unset and only the snapshot is wired.
        assertTrue(cdp.currentAdaptiveRate() > 0);
    }

    // -----------------------------------------------------------------
    // D7 — credit-price source: configured vs unconfigured
    // -----------------------------------------------------------------
    // `Cdp.ConstructorParams` has no cdtDenom field and `initialize` does not
    // set it; `setCdtDenom` is the only writer, and no deploy path called it
    // until 2026-08-15. A zero denom does not revert — the ladder skips the
    // oracle and serves `creditPriceSnapshot`. These tests pin BOTH halves:
    // the silent-degradation shape (so it stays visible) and the explicit
    // source signal that now distinguishes it from a live peg reading.

    /// @dev The D7 state itself. cdtDenom unset ⇒ the CDT feed is ignored
    ///      ENTIRELY, and the price returned is a constant that is
    ///      byte-identical to a healthy oracle reading exactly peg. Only
    ///      `creditPriceSource()` tells the two apart.
    function test_D7_CreditPrice_UnconfiguredIgnoresLiveOracle() public {
        bytes32 CDT_DENOM = bytes32("CDT");
        // A live, price-safe, clearly off-peg CDT feed.
        mockOracle.setPrice(CDT_DENOM, 105e16); // 1.05

        // ...which the CDP does not consult, because nobody wired the key.
        assertEq(cdp.cdtDenom(), bytes32(0), "precondition: denom unset");
        (Cdp.CreditPriceSource src, uint256 price) = cdp.creditPriceSource();
        assertEq(uint256(src), uint256(Cdp.CreditPriceSource.Unconfigured), "source must be Unconfigured");
        // 1e18 — the constructor snapshot — NOT the 1.05 on the feed.
        assertEq(price, 1e18, "unconfigured price must be the snapshot constant");

        // And the degradation is invisible on the consumer path: a debt read
        // reports the same peg constant while the market says 1.05.
        uint256 pid = _depositAtom(ALICE, 1_000e18);
        vm.prank(ALICE);
        cdp.increaseDebt(pid, ATOM, 10e18);
        (, uint256 consumerPrice,) = cdp.positionDebt(pid, ALICE);
        assertEq(consumerPrice, 1e18, "consumer path also runs on the constant");
    }

    /// @dev With the key wired, the same feed is honoured — the fix.
    function test_D7_CreditPrice_ConfiguredConsultsOracle() public {
        bytes32 CDT_DENOM = bytes32("CDT");
        mockOracle.setPrice(CDT_DENOM, 105e16);
        vm.prank(OWNER);
        cdp.setCdtDenom(CDT_DENOM);

        (Cdp.CreditPriceSource src, uint256 price) = cdp.creditPriceSource();
        assertEq(uint256(src), uint256(Cdp.CreditPriceSource.Oracle), "source must be Oracle");
        assertEq(price, 105e16, "configured price must be the live feed");

        // The consumer path moves with the feed — the manipulation the
        // sandbox hypotheses assumed was possible all along.
        uint256 pid = _depositAtom(ALICE, 1_000e18);
        vm.prank(ALICE);
        cdp.increaseDebt(pid, ATOM, 10e18);
        (, uint256 consumerPrice,) = cdp.positionDebt(pid, ALICE);
        assertEq(consumerPrice, 105e16, "consumer path tracks the live feed");

        // Moving the feed moves the read — the lever is genuinely live.
        mockOracle.setPrice(CDT_DENOM, 90e16);
        (, uint256 movedPrice) = cdp.creditPriceSource();
        assertEq(movedPrice, 90e16, "feed moves must propagate");
    }

    /// @dev CONFIGURED but unusable is a THIRD state, distinct from never
    ///      wired. It must still not revert (a broken oracle may not DoS
    ///      borrow-rate refresh) — but it must not read as Unconfigured
    ///      either, or the deploy gate would fire on a healthy system whose
    ///      feed is merely circuit-broken.
    function test_D7_CreditPrice_DegradedWhenFeedUnsafe() public {
        bytes32 CDT_DENOM = bytes32("CDT");
        mockOracle.setPrice(CDT_DENOM, 105e16);
        vm.startPrank(OWNER);
        cdp.setCdtDenom(CDT_DENOM);
        cdp.setCreditPrice(95e16);
        vm.stopPrank();

        mockOracle.setUnsafe(CDT_DENOM, true);
        (Cdp.CreditPriceSource src, uint256 price) = cdp.creditPriceSource();
        assertEq(uint256(src), uint256(Cdp.CreditPriceSource.OracleDegraded), "unsafe feed => OracleDegraded");
        assertEq(price, 95e16, "degraded price falls back to the snapshot");

        // A zero price on a safe feed degrades identically (the `px > 0` guard).
        mockOracle.setUnsafe(CDT_DENOM, false);
        mockOracle.setPrice(CDT_DENOM, 0);
        (Cdp.CreditPriceSource src2, uint256 price2) = cdp.creditPriceSource();
        assertEq(uint256(src2), uint256(Cdp.CreditPriceSource.OracleDegraded), "zero px => OracleDegraded");
        assertEq(price2, 95e16, "zero px falls back to the snapshot");

        // Still no revert on the live borrow path.
        uint256 pid = _depositAtom(ALICE, 1_000e18);
        vm.prank(ALICE);
        cdp.increaseDebt(pid, ATOM, 10e18);
        assertTrue(cdp.currentAdaptiveRate() > 0);
    }

    /// @dev The ladder's last rung: configured, feed dead, AND no snapshot.
    ///      Returns the peg constant rather than reverting or returning 0.
    function test_D7_CreditPrice_PegWhenSnapshotAlsoZero() public {
        bytes32 CDT_DENOM = bytes32("CDT");
        vm.startPrank(OWNER);
        cdp.setCdtDenom(CDT_DENOM);
        cdp.setCreditPrice(0);
        vm.stopPrank();
        // Feed registered but priced at 0 => oracle rung fails.
        (Cdp.CreditPriceSource src, uint256 price) = cdp.creditPriceSource();
        assertEq(uint256(src), uint256(Cdp.CreditPriceSource.OracleDegraded));
        assertEq(price, 1e18, "peg constant is the terminal rung");
    }

    // -----------------------------------------------------------------
    // Withdraw
    // -----------------------------------------------------------------

    function test_Withdraw_HappyPath_Genesis() public {
        uint256 pid = _depositAtom(ALICE, 100e18);
        uint256 atomBefore = atomToken.balanceOf(ALICE);
        vm.prank(ALICE);
        cdp.withdraw(pid, _funds(ATOM, 50e18));
        assertEq(cdp.collateralRateAssurance(ATOM), 50e18);
        // Class A: tokens flow back to caller.
        assertEq(atomToken.balanceOf(ALICE), atomBefore + 50e18);
    }

    function test_Withdraw_LockedDuringOnboardingWindow() public {
        vm.prank(ALICE);
        uint256 pid = cdp.deposit(0, ALICE, _funds(NEWASSET, 100e18));
        vm.prank(ALICE);
        vm.expectRevert();
        cdp.withdraw(pid, _funds(NEWASSET, 10e18));
    }

    function test_Withdraw_AfterOnboarding_Allowed() public {
        vm.prank(ALICE);
        uint256 pid = cdp.deposit(0, ALICE, _funds(NEWASSET, 100e18));
        vm.warp(block.timestamp + 91 days);
        discoStub.setLtv(NEWASSET, 5e17);
        vm.prank(ALICE);
        cdp.withdraw(pid, _funds(NEWASSET, 10e18));
        assertEq(cdp.collateralRateAssurance(NEWASSET), 90e18);
    }

    function test_Withdraw_RevertEmptyFunds() public {
        uint256 pid = _depositAtom(ALICE, 100e18);
        CdpInternal.Fund[] memory empty = new CdpInternal.Fund[](0);
        vm.prank(ALICE);
        vm.expectRevert(Cdp.EmptyFunds.selector);
        cdp.withdraw(pid, empty);
    }

    function test_Withdraw_RevertNotOwner() public {
        uint256 pid = _depositAtom(ALICE, 100e18);
        vm.prank(BOB);
        vm.expectRevert();
        cdp.withdraw(pid, _funds(ATOM, 10e18));
    }

    function test_Withdraw_RevertWhenAssetMissing() public {
        uint256 pid = _depositAtom(ALICE, 100e18);
        vm.prank(ALICE);
        vm.expectRevert();
        cdp.withdraw(pid, _funds(bytes32("UNKNOWN"), 10e18));
    }

    function test_Withdraw_RevertOverWithdraw() public {
        uint256 pid = _depositAtom(ALICE, 100e18);
        vm.prank(ALICE);
        vm.expectRevert();
        cdp.withdraw(pid, _funds(ATOM, 200e18));
    }

    function test_Withdraw_RevertInsolventAfterWithdraw() public {
        uint256 pid = _depositAtom(ALICE, 100e18);
        vm.prank(ALICE);
        cdp.increaseDebt(pid, ATOM, 50e18);
        vm.prank(ALICE);
        vm.expectRevert(Cdp.InsolventAfterAction.selector);
        cdp.withdraw(pid, _funds(ATOM, 95e18));
    }

    function test_Withdraw_RevertOnDuplicateAsset() public {
        uint256 pid = _depositAtom(ALICE, 100e18);
        CdpInternal.Fund[] memory dup = new CdpInternal.Fund[](2);
        dup[0] = CdpInternal.Fund({denom: ATOM, amount: 5e18});
        dup[1] = CdpInternal.Fund({denom: ATOM, amount: 5e18});
        vm.prank(ALICE);
        vm.expectRevert();
        cdp.withdraw(pid, dup);
    }

    function test_Withdraw_SplicesEmptyCollateralEntry() public {
        // Audit M-6 — fully draining a collateral entry should remove it
        // from the array.
        uint256 pid = _depositAtom(ALICE, 100e18);
        vm.prank(ALICE);
        cdp.withdraw(pid, _funds(ATOM, 100e18));
        (,,,, uint256 collLen,) = cdp.position(pid);
        assertEq(collLen, 0);
    }

    // -----------------------------------------------------------------
    // Repay
    // -----------------------------------------------------------------

    function test_Repay_HappyPath() public {
        uint256 pid = _depositAtom(ALICE, 100e18);
        vm.prank(ALICE);
        cdp.increaseDebt(pid, ATOM, 50e18);
        uint256 cdtBefore = cdt.balanceOf(ALICE);
        vm.prank(ALICE);
        cdp.repay(pid, ALICE, 30e18, ATOM);
        // T3 regression: repay now DECREMENTS the sole counter (was the bug — cdt_minted
        // only fell on the Auction path before). Position-only: 50 borrow − 30 repay = 20e18.
        assertEq(cdp.creditMinted(), 20e18);
        // Class A: 30e18 CDT pulled and burned.
        assertEq(cdt.balanceOf(ALICE), cdtBefore - 30e18);
    }

    function test_Repay_PartialDrainsLifo() public {
        uint256 pid = _depositAtom(ALICE, 200e18);
        vm.startPrank(ALICE);
        cdp.increaseDebt(pid, ATOM, 30e18);
        cdp.increaseDebt(pid, ATOM, 20e18);
        vm.stopPrank();
        vm.prank(ALICE);
        cdp.repay(pid, ALICE, 25e18, ATOM);
        assertEq(cdp.positionDebt(pid), 25e18);
    }

    function test_Repay_ExcessRefunded() public {
        // Parity M-6 — Rust refunds the excess instead of reverting.
        uint256 pid = _depositAtom(ALICE, 100e18);
        vm.prank(ALICE);
        cdp.increaseDebt(pid, ATOM, 50e18);
        uint256 cdtBefore = cdt.balanceOf(ALICE);
        vm.prank(ALICE);
        cdp.repay(pid, ALICE, 80e18, ATOM); // 30 over
        assertEq(cdp.creditMinted(), 0); // T3: creditMinted() is position-only (nets out genesis); fully retired ⇒ 0
        // 50 burned, 30 refunded → net -50.
        assertEq(cdt.balanceOf(ALICE), cdtBefore - 50e18);
    }

    function test_Repay_RevertZero() public {
        uint256 pid = _depositAtom(ALICE, 100e18);
        vm.prank(ALICE);
        vm.expectRevert(Cdp.ZeroAmount.selector);
        cdp.repay(pid, ALICE, 0, ATOM);
    }

    function test_Repay_RevertWrongOwner() public {
        uint256 pid = _depositAtom(ALICE, 100e18);
        vm.prank(BOB);
        vm.expectRevert();
        cdp.repay(pid, BOB, 10e18, ATOM);
    }

    // REMEDIATION (Stream 3.D revert): `test_Repay_RevertWhenFrozen`
    // deleted — see deposit equivalent above.

    // -----------------------------------------------------------------
    // ClosePosition
    // -----------------------------------------------------------------

    function test_ClosePosition_HappyPath() public {
        uint256 pid = _depositAtom(ALICE, 100e18);
        vm.prank(ALICE);
        cdp.increaseDebt(pid, ATOM, 40e18);
        vm.prank(ALICE);
        cdp.closePosition(pid, MembraneConstants.DECIMAL_FRACTIONAL, ATOM); // 100%
        assertEq(cdp.creditMinted(), 0); // T3: creditMinted() is position-only (nets out genesis); fully retired ⇒ 0
    }

    function test_ClosePosition_PartialClose() public {
        uint256 pid = _depositAtom(ALICE, 100e18);
        vm.prank(ALICE);
        cdp.increaseDebt(pid, ATOM, 40e18);
        vm.prank(ALICE);
        cdp.closePosition(pid, 5e17, ATOM); // 50%
        assertEq(cdp.positionDebt(pid), 20e18);
    }

    function test_ClosePosition_ClampsAbove100Pct() public {
        // Parity Min-1 — Rust clamps to 1e18 instead of reverting.
        uint256 pid = _depositAtom(ALICE, 100e18);
        vm.prank(ALICE);
        cdp.increaseDebt(pid, ATOM, 40e18);
        vm.prank(ALICE);
        cdp.closePosition(pid, MembraneConstants.DECIMAL_FRACTIONAL + 1, ATOM);
        assertEq(cdp.creditMinted(), 0); // T3: creditMinted() is position-only (nets out genesis); fully retired ⇒ 0
    }

    function test_ClosePosition_RevertZeroPct() public {
        uint256 pid = _depositAtom(ALICE, 100e18);
        vm.prank(ALICE);
        vm.expectRevert(Cdp.ZeroAmount.selector);
        cdp.closePosition(pid, 0, ATOM);
    }

    function test_ClosePosition_RevertNotOwner() public {
        uint256 pid = _depositAtom(ALICE, 100e18);
        vm.prank(BOB);
        vm.expectRevert();
        cdp.closePosition(pid, 5e17, ATOM);
    }

    // REMEDIATION (Stream 3.D revert): `test_ClosePosition_RevertWhenFrozen`
    // deleted — see deposit equivalent above.

    function test_ClosePosition_DecrementsBorrowAssetLedger() public {
        // Audit M-7 — borrow-asset ledger must be decremented.
        uint256 pid = _depositAtom(ALICE, 100e18);
        vm.prank(ALICE);
        cdp.increaseDebt(pid, ATOM, 40e18);
        assertEq(cdp.totalBorrowedAgainst(ATOM), 40e18);
        vm.prank(ALICE);
        cdp.closePosition(pid, MembraneConstants.DECIMAL_FRACTIONAL, ATOM);
        assertEq(cdp.totalBorrowedAgainst(ATOM), 0);
    }

    // -----------------------------------------------------------------
    // Bad-debt cascade — assert order, conservation, and re-entry
    // -----------------------------------------------------------------

    function _cascade(bytes32 a, uint256 amount) internal {
        // Phase O Stream 3.A — `setLiquidationEngine` was removed. Drive
        // `recordPendingBadDebt` by impersonating the wired mEngine via
        // `vm.prank`.
        vm.prank(address(mEngine));
        cdp.recordPendingBadDebt(a, amount);
    }

    function test_BadDebt_Cascade_AllStepsExecuteInOrder() public {
        mReserve.setCapacity(30);
        mDisco.setCapacity(20);
        mJunior.setCapacity(25);
        mSenior.setCapacity(15);

        _cascade(ATOM, 100);
        assertEq(mReserve.absorbedTotal(), 30);
        assertEq(mDisco.reservedTotal(), 20);
        assertEq(mJunior.absorbedTotal(), 25);
        assertEq(mSenior.absorbedTotal(), 15);
        assertEq(mSenior.residualReturned(), 10);
        assertEq(mReserve.absorbedTotal() + mDisco.reservedTotal() + mJunior.absorbedTotal() + mSenior.absorbedTotal() + mSenior.residualReturned(), 100);
    }

    function test_BadDebt_Cascade_ReserveCoversFully() public {
        mReserve.setCapacity(100);
        mDisco.setCapacity(0);
        mJunior.setCapacity(0);
        mSenior.setCapacity(0);
        _cascade(ATOM, 100);
        assertEq(mReserve.absorbedTotal(), 100);
        assertEq(mDisco.reservedTotal(), 0);
        assertEq(mJunior.absorbedTotal(), 0);
        assertEq(mSenior.absorbedTotal(), 0);
    }

    function test_BadDebt_Cascade_OnlyHaircut() public {
        mReserve.setCapacity(0);
        mDisco.setCapacity(0);
        mJunior.setCapacity(0);
        mSenior.setCapacity(0);
        _cascade(ATOM, 100);
        assertEq(mSenior.residualReturned(), 100);
    }

    function test_BadDebt_Cascade_RevertOnUnauthorizedCall() public {
        // Audit M-3 — only the LiquidationEngine may call recordPendingBadDebt.
        vm.prank(BOB);
        vm.expectRevert();
        cdp.recordPendingBadDebt(ATOM, 100);
    }

    /// @notice REGRESSION (H5): a reverting cross-organ absorber must NOT brick
    ///         the bad-debt cascade (and therefore liquidations system-wide).
    ///         Pre-fix, the senior absorber's revert bubbled up through
    ///         `_absorbBadDebt` → `recordPendingBadDebt` → `liquidate()`,
    ///         freezing ALL liquidations. Post-fix, each step is try/catch'd:
    ///         the broken step absorbs 0 and the residual flows on as haircut.
    function test_BadDebt_Cascade_H5_RevertingAbsorberDoesNotBrick() public {
        mReserve.setCapacity(30);
        mDisco.setCapacity(20);
        mJunior.setCapacity(25);
        mSenior.setCapacity(15);
        mSenior.setRevert(true); // senior absorber is broken / paused

        // Must NOT revert (pre-fix this reverted the whole cascade).
        _cascade(ATOM, 100);

        // Earlier stops still absorbed; the broken senior contributed nothing.
        assertEq(mReserve.absorbedTotal(), 30, "reserve still absorbed");
        assertEq(mDisco.reservedTotal(), 20, "disco still reserved");
        assertEq(mJunior.absorbedTotal(), 25, "junior still absorbed");
        assertEq(mSenior.absorbedTotal(), 0, "reverting senior absorbed nothing");
    }

    function test_AuctionShortfall_ReentersAtStep3() public {
        mJunior.setCapacity(30);
        mSenior.setCapacity(15);
        vm.prank(AUCTION_ADDR);
        cdp.handleAuctionShortfall(ATOM, 60);
        assertEq(mJunior.absorbedTotal(), 30);
        assertEq(mSenior.absorbedTotal(), 15);
        assertEq(mSenior.residualReturned(), 15);
        assertEq(mReserve.absorbedTotal(), 0);
        assertEq(mDisco.reservedTotal(), 0);
    }

    function test_AuctionShortfall_RevertNotAuction() public {
        vm.prank(BOB);
        vm.expectRevert(Cdp.NotAuction.selector);
        cdp.handleAuctionShortfall(ATOM, 60);
    }

    // -----------------------------------------------------------------
    // Liquidation
    // -----------------------------------------------------------------

    function test_Liquidate_RoutesEngineAndCascadesResidual() public {
        uint256 pid = _depositAtom(ALICE, 100e18);
        vm.prank(ALICE);
        cdp.increaseDebt(pid, ATOM, 50e18);
        // Trigger insolvency by dropping the oracle price.
        mockOracle.setPrice(ATOM, 4e17); // 40 cents
        mEngine.arm(ATOM, 100);
        mReserve.setCapacity(40);
        mDisco.setCapacity(20);
        mJunior.setCapacity(20);
        mSenior.setCapacity(15);
        vm.prank(LIQ);
        cdp.liquidate(pid, ALICE);

        assertEq(mReserve.absorbedTotal(), 40);
        assertEq(mDisco.reservedTotal(), 20);
        assertEq(mJunior.absorbedTotal(), 20);
        assertEq(mSenior.absorbedTotal(), 15);
        assertEq(mSenior.residualReturned(), 5);
    }

    /// @notice A terminal bad-debt callback may create one recovery cap only
    ///         while the liquidated position still has measured CuratorVault
    ///         principal. Multiple collateral-denom sink chunks accumulate on
    ///         that one position rather than multiplying across its vaults.
    function test_Liquidate_TerminalBadDebtWithSurvivingDeploymentRecordsExactPositionCap() public {
        uint256 pid = _depositAtom(ALICE, 100e18);
        vm.prank(ALICE);
        cdp.increaseDebt(pid, ATOM, 50e18);

        MockRecoveryAllocator allocator = new MockRecoveryAllocator(cdp);
        vm.prank(OWNER);
        cdp.setCuratorAllocator(address(allocator));
        allocator.bind(pid, ALICE, address(0xCA11), 25e18);
        allocator.bind(pid, ALICE, address(0xCA12), 75e18);
        assertEq(cdp.deployedToLength(pid), 2, "fixture did not bind two CuratorVault pointers");

        mockOracle.setPrice(ATOM, 4e17);
        mEngine.arm(ATOM, 40e18);
        mEngine.armAdditional(NEWASSET, 60e18);
        vm.prank(LIQ);
        cdp.liquidate(pid, ALICE);

        assertEq(cdp.badDebtRecoveryDue(pid), 100e18, "multi-denom bad debt did not form one exact cap");
    }

    /// @notice Engine-authenticated waterfall calls outside an active
    ///         liquidation cannot fabricate a position recovery lien.
    function test_BadDebtRecoveryDue_RequiresActivePositionLiquidationContext() public {
        uint256 pid = _depositAtom(ALICE, 100e18);
        MockRecoveryAllocator allocator = new MockRecoveryAllocator(cdp);
        vm.prank(OWNER);
        cdp.setCuratorAllocator(address(allocator));
        allocator.bind(pid, ALICE, address(0xCA11), 25e18);

        vm.prank(address(mEngine));
        cdp.recordPendingBadDebt(ATOM, 10e18);

        assertEq(cdp.badDebtRecoveryDue(pid), 0, "out-of-band callback fabricated recovery due");
    }

    /// @notice Terminal bad debt without surviving deployment principal has
    ///         no future CuratorVault principal from which it could recover.
    function test_Liquidate_TerminalBadDebtWithoutDeploymentRecordsNoRecoveryCap() public {
        uint256 pid = _depositAtom(ALICE, 100e18);
        vm.prank(ALICE);
        cdp.increaseDebt(pid, ATOM, 50e18);
        mockOracle.setPrice(ATOM, 4e17);
        mEngine.arm(ATOM, 100e18);

        vm.prank(LIQ);
        cdp.liquidate(pid, ALICE);

        assertEq(cdp.badDebtRecoveryDue(pid), 0, "unbacked position received recovery cap");
    }

    // REGRESSION (Track 1.C / B-1): after a successful liquidate, the
    // position MUST be marked non-existent so a second call from the same
    // (or any) keeper reverts at the `PositionNotFound` gate. Without the
    // B-1 fix, the position's stored state was untouched and an attacker
    // could replay the cascade — siphoning caller-fees on every call.
    function test_Liquidate_PositionClosedAfterCascade_BlocksReplay() public {
        uint256 pid = _depositAtom(ALICE, 100e18);
        vm.prank(ALICE);
        cdp.increaseDebt(pid, ATOM, 50e18);
        mockOracle.setPrice(ATOM, 4e17);
        mEngine.arm(ATOM, 100);
        mReserve.setCapacity(40);
        mDisco.setCapacity(20);
        mJunior.setCapacity(20);
        mSenior.setCapacity(15);

        // First liquidation: success.
        vm.prank(LIQ);
        cdp.liquidate(pid, ALICE);

        // Replay attempt: must revert because the position no longer exists.
        vm.prank(LIQ);
        vm.expectRevert(abi.encodeWithSelector(Cdp.PositionNotFound.selector, pid));
        cdp.liquidate(pid, ALICE);
    }

    function test_Liquidate_RevertSolvent() public {
        uint256 pid = _depositAtom(ALICE, 100e18);
        vm.prank(ALICE);
        cdp.increaseDebt(pid, ATOM, 50e18);
        vm.prank(LIQ);
        vm.expectRevert(Cdp.InsolventAfterAction.selector);
        cdp.liquidate(pid, ALICE);
    }

    // -----------------------------------------------------------------
    // F2/F3/F4 — deposit/withdraw audit fixes
    // -----------------------------------------------------------------

    /// Deploy default: `debtMinimum == 0` is the sentinel for "use
    /// MembraneDeploymentDefaults.DEBT_MINIMUM" (~$100), applied at construction
    /// so the deployer need not pass it. A non-zero value is used as-is.
    function test_Constructor_DebtMinimumDefaultsWhenZero() public {
        cp.debtMinimum = 0;
        Cdp c = new Cdp(cp);
        assertEq(c.debtMinimum(), MembraneDeploymentDefaults.DEBT_MINIMUM, "0 -> default");
        assertEq(c.debtMinimum(), 100e18, "~$100");

        cp.debtMinimum = 7e18;
        Cdp c2 = new Cdp(cp);
        assertEq(c2.debtMinimum(), 7e18, "non-zero used as-is");
    }

    /// F3: depositing a denom with no registered ERC20 reverts (was credited
    /// "accounting-only" — phantom collateral).
    function test_F3_Deposit_RevertsOnUnregisteredCollateral() public {
        bytes32 foo = bytes32("FOO");
        vm.prank(ALICE);
        vm.expectRevert(abi.encodeWithSelector(Cdp.UnregisteredCollateral.selector, foo));
        cdp.deposit(0, ALICE, _funds(foo, 1e18));
    }

    /// F4: a fee-on-transfer token credits the RECEIVED amount (98), not the
    /// nominal amount (100) — so position collateral matches the vault balance.
    function test_F4_Deposit_CreditsReceivedNotNominal() public {
        // `setAssetToken` is now create-once (AAW-R3), so instead of overwriting
        // ATOM (wired in setUp) we register the fee token on a FRESH denom —
        // onboarded on the REAL Collateral exactly like NEWASSET (setUp:411).
        // Deposit is not affected by the onboarding window (only withdraw is).
        bytes32 feeDenom = bytes32("FEEASSET");
        MockFeeToken ft = new MockFeeToken();

        V3PoolSelector.Route memory route;
        route.pools = new address[](1);
        route.fees = new uint24[](1);
        route.zeroForOne = new bool[](1);
        route.length = 1;
        uint64 we = uint64(block.timestamp + collateral.ONBOARDING_WINDOW_DURATION());
        vm.prank(collateral.ltvDiscoContract());
        collateral.maybeOnboard(feeDenom, route, 4e17, we);
        mockOracle.setPrice(feeDenom, 1e18);

        vm.startPrank(OWNER);
        cdp.registerSupplyCap(feeDenom, 1_000_000e18);
        cdp.setAssetToken(feeDenom, address(ft));
        vm.stopPrank();

        ft.mint(ALICE, 100e18);
        vm.prank(ALICE);
        ft.approve(address(cdp), type(uint256).max);

        vm.prank(ALICE);
        uint256 pid = cdp.deposit(0, ALICE, _funds(feeDenom, 100e18));

        // 2% fee → 98 received. price 1 → collateral value 98, not 100.
        assertEq(cdp.positionCollateralValue(pid), 98e18, "credits received (98), not nominal (100)");
    }

    /// F2: withdraw reverts when a NON-withdrawn collateral asset has an unsafe
    /// price (the solvency check values all collateral, so all must be safe).
    function test_F2_Withdraw_RevertsWhenOtherAssetPriceUnsafe() public {
        uint256 pid = _depositAtom(ALICE, 100e18); // ATOM
        vm.prank(ALICE);
        cdp.deposit(pid, ALICE, _funds(NEWASSET, 100e18)); // add NEWASSET

        mockOracle.setUnsafe(NEWASSET, true); // non-withdrawn asset unsafe

        vm.prank(ALICE);
        vm.expectRevert(abi.encodeWithSelector(Cdp.PriceUnsafe.selector, NEWASSET));
        cdp.withdraw(pid, _funds(ATOM, 10e18)); // withdrawing ATOM (which IS safe)
    }

    // -----------------------------------------------------------------
    // Peg-debt drain fix — peg debt was minted but NEVER repayable
    // -----------------------------------------------------------------

    /// Regression: before the fix, `peg_rate_segments` was created by
    /// `increaseDebt(pegDebt=true)` but never drained by repay/close/liquidate,
    /// so peg debt could never be repaid and totalPositionDebt counted it
    /// forever. After the fix, repay drains the regular pool then the peg pool.
    function test_PegDebt_CanBeRepaid() public {
        MockTransmuterPegSwap pegTm = new MockTransmuterPegSwap();
        vm.prank(OWNER);
        cdp.setTransmuterForPeg(address(pegTm));

        uint256 pid = _depositAtom(ALICE, 1_000e18);

        vm.prank(ALICE);
        cdp.increaseDebt(pid, ATOM, 50e18, true); // 100% into the peg variable pool

        assertEq(cdp.positionDebt(pid), 50e18, "peg debt counts toward total");
        assertGt(cdp.pegRateSegmentsLength(pid), 0, "peg segment created");

        // Give ALICE CDT and repay the whole peg debt.
        _mintAndApprove(ALICE, 50e18);
        vm.prank(ALICE);
        cdp.repay(pid, ALICE, 50e18, ATOM);

        assertEq(cdp.positionDebt(pid), 0, "peg debt fully repaid (impossible before fix)");
        assertEq(cdp.pegRateSegmentsLength(pid), 0, "peg segments drained");
    }

    // -----------------------------------------------------------------
    // F1 — partial liquidation settlement (reduce-not-zero, stays open)
    // -----------------------------------------------------------------

    /// End-to-end: an insolvent-but-recoverable position is PARTIALLY liquidated.
    /// CDP reads the engine's result and reduces the position (collateral + debt)
    /// instead of zeroing it — the borrower keeps the residual and the position
    /// stays OPEN (and solvent).
    function test_F1_PartialLiquidation_ReducesAndStaysOpen() public {
        uint256 pid = _depositAtom(ALICE, 100e18); // 100 ATOM
        vm.prank(ALICE);
        cdp.increaseDebt(pid, ATOM, 50e18); // debt 50, LTV 0.5 @ price 1

        // Mild insolvency: price 0.6 → collateral value 60 (> debt 50, recoverable),
        // LTV 0.83 > maxLTV 0.7 → liquidatable.
        mockOracle.setPrice(ATOM, 6e17);

        // Engine reports a PARTIAL: repaid 15, seized 10 ATOM (remaining 90), open.
        // Post-op: collateral value 90*0.6 = 54, debt 35; 35 <= 54*0.7 = 37.8 → solvent.
        bytes32[] memory denoms = new bytes32[](1);
        denoms[0] = ATOM;
        uint256[] memory amts = new uint256[](1);
        amts[0] = 90e18;
        mEngine.armResult(pid, ALICE, 15e18, false, denoms, amts);

        vm.prank(LIQ);
        cdp.liquidate(pid, ALICE);

        // Reduced, NOT zeroed; position still open.
        assertEq(cdp.positionDebt(pid), 35e18, "debt reduced by repaid (50 - 15)");
        assertEq(cdp.positionCollateralValue(pid), 54e18, "collateral reduced to 90 ATOM @ 0.6");
    }

    // -----------------------------------------------------------------
    // Post-liquidation check: LTV MUST NOT INCREASE (owner-ruled 2026-09-17;
    // replaces the full-solvency assert on the liquidate path only).
    // Pre for all three: 100 ATOM @ 0.6 = 60 value, debt 50 ⇒ LTV 83.3% > 70%.
    // -----------------------------------------------------------------

    function _armLtvCase(uint256 repaid, uint256 remainingAtom) internal returns (uint256 pid) {
        pid = _depositAtom(ALICE, 100e18);
        vm.prank(ALICE);
        cdp.increaseDebt(pid, ATOM, 50e18);
        mockOracle.setPrice(ATOM, 6e17);
        bytes32[] memory denoms = new bytes32[](1);
        denoms[0] = ATOM;
        uint256[] memory amts = new uint256[](1);
        amts[0] = remainingAtom;
        mEngine.armResult(pid, ALICE, repaid, false, denoms, amts);
    }

    /// PARTIAL PROGRESS COMMITS. Thin fill at a REALISTIC premium: repaid 5 CDT,
    /// seized 8.58 ATOM (= 5 / 0.6 at par, +3% bidder premium). Post: debt 45 /
    /// (91.42 × 0.6 = 54.852) = 82.0% — BETTER than 83.3% but still ABOVE the
    /// 70% max LTV. The old full-solvency assert reverted this (45 > 54.852 × 0.7
    /// = 38.4), turning partial progress into NO progress; now it lands.
    function test_Liquidate_PartialProgress_StillAboveMaxLtv_Commits() public {
        uint256 pid = _armLtvCase(5e18, 9142e16);
        vm.prank(LIQ);
        cdp.liquidate(pid, ALICE);
        assertEq(cdp.positionDebt(pid), 45e18, "repayment committed");
        assertEq(cdp.positionCollateralValue(pid), 54852e15, "seizure committed (liquidator took a 3% premium)");
        // Still past the line (the property the old assert refused): 45 > 54.852 × 0.7.
        assertGt(uint256(45e18), uint256(54852e15) * 7 / 10, "precondition of the test's point: still above max LTV");
    }

    /// THE BARRIER STILL BITES. Attacker direction: a keeper / faulty engine
    /// wants MORE collateral out per unit of debt repaid — i.e. a HIGHER LTV.
    /// Repaid 5 but seized 20 ATOM: 45 / (80 × 0.6 = 48) = 93.75% > 83.3% ⇒ revert,
    /// and nothing sticks.
    function test_Liquidate_RaisingLtv_Reverts() public {
        uint256 pid = _armLtvCase(5e18, 80e18);
        vm.prank(LIQ);
        vm.expectRevert(abi.encodeWithSelector(Cdp.LiquidationRaisedLtv.selector, pid));
        cdp.liquidate(pid, ALICE);
        assertEq(cdp.positionDebt(pid), 50e18, "rolled back");
        assertEq(cdp.positionCollateralValue(pid), 60e18, "rolled back");
    }

    // -----------------------------------------------------------------
    // Q94 — owner ruling 2026-11-19 (board Q89 decision D1, option B): a
    // liquidation MAY raise the LTV when the fill comes from the queue. The
    // sell wall is still judged, against the LTV at the start of the call.
    // These are the CDP-side rule cases, with the engine's report set by hand.
    // The real Cdp -> engine -> queue path is in
    // `test/regression/Q94QueueFillMayRaiseLtv.t.sol`.
    // Pre for all: 100 ATOM @ 0.6 = 60 value, debt 50 => LTV 83.3%.
    // -----------------------------------------------------------------

    /// Queue only. Repaid 5, seized 20 ATOM (the case that reverts above), but
    /// the engine reports that all 5 came from the queue. It lands.
    function test_Q94_QueueFill_RaisingLtv_Lands() public {
        uint256 pid = _armLtvCase(5e18, 80e18);
        mEngine.armFills(5e18, 0, 0);
        vm.prank(LIQ);
        cdp.liquidate(pid, ALICE);
        assertEq(cdp.positionDebt(pid), 45e18, "repayment committed");
        assertEq(cdp.positionCollateralValue(pid), 48e18, "seizure committed");
        assertGt(uint256(45e18) * 60e18, uint256(50e18) * 48e18, "the point: the LTV is higher than before");
    }

    /// Queue fill plus a sell-wall leg BELOW the line. The wall sold 6 of
    /// value (10 ATOM) for 4 CDT: 4 / 6 = 66.7% < 83.3%. Attacker direction: a
    /// keeper posts a small bid so that its sandwich of the wall is not
    /// checked. It reverts and nothing sticks.
    function test_Q94_QueueFill_DoesNotExcuseABadWallLeg() public {
        uint256 pid = _armLtvCase(5e18, 80e18);
        mEngine.armFills(1e18, 4e18, 6e18);
        vm.prank(LIQ);
        vm.expectRevert(abi.encodeWithSelector(Cdp.LiquidationRaisedLtv.selector, pid));
        cdp.liquidate(pid, ALICE);
        assertEq(cdp.positionDebt(pid), 50e18, "rolled back");
        assertEq(cdp.positionCollateralValue(pid), 60e18, "rolled back");
    }

    /// Queue fill plus a sell-wall leg AT the line (5 CDT for 6 of value =
    /// 83.3% exactly) and one wei above it. Both land. One wei below reverts.
    function test_Q94_WallLeg_Boundary() public {
        uint256 pid = _armLtvCase(6e18, 80e18);
        // debtPre 50, cvPre 60: the line is wallRepaid * 60 >= 50 * wallSold.
        mEngine.armFills(1e18, 5e18 - 1, 6e18);
        vm.prank(LIQ);
        vm.expectRevert(abi.encodeWithSelector(Cdp.LiquidationRaisedLtv.selector, pid));
        cdp.liquidate(pid, ALICE);

        mEngine.armFills(1e18, 5e18, 6e18);
        vm.prank(LIQ);
        cdp.liquidate(pid, ALICE);
        assertEq(cdp.positionDebt(pid), 44e18, "lands at the line");
    }

    /// No queue fill: a fair wall report does not help. The whole call is
    /// judged as before (fee and wall together).
    function test_Q94_NoQueueFill_WholeCallStillJudged() public {
        uint256 pid = _armLtvCase(5e18, 80e18);
        mEngine.armFills(0, 5e18, 5e18);
        vm.prank(LIQ);
        vm.expectRevert(abi.encodeWithSelector(Cdp.LiquidationRaisedLtv.selector, pid));
        cdp.liquidate(pid, ALICE);
    }

    /// Boundary: an LTV left EXACTLY unchanged is allowed ("must not increase").
    /// Repaid 5 (debt 45 = 90% of 50) and seized 10 ATOM (90 = 90% of 100).
    function test_Liquidate_LtvUnchanged_Allowed() public {
        uint256 pid = _armLtvCase(5e18, 90e18);
        vm.prank(LIQ);
        cdp.liquidate(pid, ALICE);
        assertEq(cdp.positionDebt(pid), 45e18);
        assertEq(cdp.positionCollateralValue(pid), 54e18);
    }

    /// T3 double-retire guard: a Step-1.5 venue recall that is ALSO included in
    /// the engine's partial `debtRepaid` must retire the recalled principal
    /// EXACTLY ONCE (in `applyVenueRecall`), not again in the partial settlement.
    /// Pre-fix, the recalled 10 was retired twice → debt 25 / creditMinted −25.
    function test_F1_VenueRecall_PartialLiq_RetiresRecallOnce() public {
        uint256 pid = _depositAtom(ALICE, 100e18);
        vm.prank(ALICE);
        cdp.increaseDebt(pid, ATOM, 50e18); // debt 50
        uint256 mintedBefore = cdp.creditMinted();

        mockOracle.setPrice(ATOM, 6e17); // liquidatable

        // Engine recalls 10 from a venue (drains + retires 10 inside the CDP),
        // then reports a PARTIAL repaid of 15 that INCLUDES that 10 (10 recall + 5 cascade).
        mEngine.armRecall(pid, address(0xBEEF), 10e18);
        vm.prank(OWNER);
        cdt.mint(address(cdp), 10e18); // mock the real engine's pre-callback CDT transfer
        bytes32[] memory denoms = new bytes32[](1);
        denoms[0] = ATOM;
        uint256[] memory amts = new uint256[](1);
        amts[0] = 90e18; // 10 ATOM seized for the cascade
        mEngine.armResult(pid, ALICE, 15e18, false, denoms, amts);

        vm.prank(LIQ);
        cdp.liquidate(pid, ALICE);

        // Retired 15 TOTAL (10 recall + 5 cascade), not 25 (recall counted twice).
        assertEq(cdp.creditMinted(), mintedBefore - 15e18, "recalled principal retired exactly once");
        assertEq(cdp.positionDebt(pid), 35e18, "debt reduced by recall+cascade once (50 - 15)");
    }

    /// T3 partial-recall (belt-and-suspenders): the CDP nets the ACTUAL recovered
    /// amount summed across MULTIPLE venues — never a nominal request. Two recalls
    /// (10 + 15) that also appear in the partial `debtRepaid` are each retired
    /// once; only the 5 cascade remainder is settled by the partial branch.
    function test_F1_VenueRecall_MultiVenue_SumsAndNetsOnce() public {
        uint256 pid = _depositAtom(ALICE, 100e18);
        vm.prank(ALICE);
        cdp.increaseDebt(pid, ATOM, 60e18); // debt 60
        uint256 mintedBefore = cdp.creditMinted();
        mockOracle.setPrice(ATOM, 6e17);

        mEngine.armRecall(pid, address(0xA11), 10e18);
        mEngine.armRecall(pid, address(0xB22), 15e18);
        vm.prank(OWNER);
        cdt.mint(address(cdp), 25e18); // mock both real engine balance deltas
        bytes32[] memory denoms = new bytes32[](1);
        denoms[0] = ATOM;
        uint256[] memory amts = new uint256[](1);
        amts[0] = 90e18;
        mEngine.armResult(pid, ALICE, 30e18, false, denoms, amts); // 25 recall + 5 cascade

        vm.prank(LIQ);
        cdp.liquidate(pid, ALICE);

        // Retired 30 total (10 + 15 recalls once each + 5 cascade), not 55.
        assertEq(cdp.creditMinted(), mintedBefore - 30e18, "multi-venue recalls netted, each retired once");
        assertEq(cdp.positionDebt(pid), 30e18, "debt 60 - 30");
    }

    /// T3: the recall accumulator is RESET per `liquidate` — a recall in one
    /// liquidation must not bleed into the netting of the next.
    function test_F1_VenueRecall_AccumulatorResetsBetweenLiquidations() public {
        uint256 pid1 = _depositAtom(ALICE, 100e18);
        vm.prank(ALICE);
        cdp.increaseDebt(pid1, ATOM, 50e18);
        uint256 pid2 = _depositAtom(BOB, 100e18);
        vm.prank(BOB);
        cdp.increaseDebt(pid2, ATOM, 50e18);

        mockOracle.setPrice(ATOM, 6e17);
        bytes32[] memory denoms = new bytes32[](1);
        denoms[0] = ATOM;
        uint256[] memory amts = new uint256[](1);
        amts[0] = 90e18;

        // pos1: liquidated WITH a 10 recall + partial 15.
        mEngine.armRecall(pid1, address(0xBEEF), 10e18);
        vm.prank(OWNER);
        cdt.mint(address(cdp), 10e18); // mock the real engine's pre-callback CDT transfer
        mEngine.armResult(pid1, ALICE, 15e18, false, denoms, amts);
        vm.prank(LIQ);
        cdp.liquidate(pid1, ALICE);

        // pos2: liquidated with NO recall + partial 20. Were the accumulator not
        // reset, cascadeRepaid would be 20 - 10 (stale) = 10 → debt 40 (under-drain).
        mEngine.armResult(pid2, BOB, 20e18, false, denoms, amts);
        vm.prank(LIQ);
        cdp.liquidate(pid2, BOB);

        assertEq(cdp.positionDebt(pid2), 30e18, "pos2 drained by 20 (accumulator reset), not 10");
    }

    /// End-to-end: when the engine reports the collateral exhausted
    /// (fullyLiquidated), CDP closes the position — a replay reverts.
    function test_F1_FullyLiquidated_ClosesViaResult() public {
        uint256 pid = _depositAtom(ALICE, 100e18);
        vm.prank(ALICE);
        cdp.increaseDebt(pid, ATOM, 50e18);
        mockOracle.setPrice(ATOM, 4e17); // deeply underwater

        bytes32[] memory denoms = new bytes32[](0);
        uint256[] memory amts = new uint256[](0);
        mEngine.armResult(pid, ALICE, 20e18, true, denoms, amts); // fully liquidated

        vm.prank(LIQ);
        cdp.liquidate(pid, ALICE);

        // Closed → replay reverts at the PositionNotFound gate.
        vm.prank(LIQ);
        vm.expectRevert(abi.encodeWithSelector(Cdp.PositionNotFound.selector, pid));
        cdp.liquidate(pid, ALICE);
    }

    function test_Liquidate_RevertWrongOwner() public {
        uint256 pid = _depositAtom(ALICE, 100e18);
        vm.prank(LIQ);
        vm.expectRevert();
        cdp.liquidate(pid, BOB);
    }

    // REMEDIATION (Stream 3.D revert): `test_Liquidate_RevertWhenFrozen`
    // deleted — the persistent freeze flag is gone.

    function test_Liquidate_RevertWithin1hPostUnfreezeGrace() public {
        // Parity C-4 — 1-hour grace after unfreeze. The `freezeTimer`
        // storage remains in service of the per-asset bad-debt freeze
        // path; we stamp it directly to drive the grace gate.
        uint256 pid = _depositAtom(ALICE, 100e18);
        vm.prank(ALICE);
        cdp.increaseDebt(pid, ATOM, 50e18);
        mockOracle.setPrice(ATOM, 4e17);

        _stampFreezeTimerStart();
        _stampFreezeTimerEnd();

        // Inside the 1-hour window — revert.
        vm.prank(LIQ);
        vm.expectRevert();
        cdp.liquidate(pid, ALICE);

        // After 1 hour + 1 — succeed.
        vm.warp(block.timestamp + 1 hours + 1);
        mEngine.arm(ATOM, 0);
        vm.prank(LIQ);
        cdp.liquidate(pid, ALICE);
    }

    function test_Liquidate_RevertPriceUnsafe() public {
        uint256 pid = _depositAtom(ALICE, 100e18);
        vm.prank(ALICE);
        cdp.increaseDebt(pid, ATOM, 50e18);
        mockOracle.setPrice(ATOM, 4e17);
        mockOracle.setUnsafe(ATOM, true);
        vm.prank(LIQ);
        vm.expectRevert();
        cdp.liquidate(pid, ALICE);
    }

    // -----------------------------------------------------------------
    // Accrue (new API)
    // -----------------------------------------------------------------

    function test_Accrue_GlobalNoPositions() public {
        vm.warp(block.timestamp + 3600);
        cdp.accrue(ALICE, _emptyIds());
    }

    function test_Accrue_PerPositionInterest() public {
        // Set discount to zero so we observe the raw accrual.
        uint256 pid = _depositAtom(ALICE, 1000e18);
        vm.prank(ALICE);
        cdp.increaseDebt(pid, ATOM, 100e18);

        uint256 debtBefore = cdp.positionDebt(pid);
        vm.warp(block.timestamp + 365 days);
        cdp.accrue(ALICE, _idArr(pid));
        uint256 debtAfter = cdp.positionDebt(pid);
        // Class D: per-segment interest should accrue at the configured 5%.
        assertGt(debtAfter, debtBefore);
    }

    /// @notice REGRESSION (H1): the system debt ledgers track PRINCIPAL only
    ///         (incremented by principal at borrow, never by accrued interest).
    ///         A repay that includes accrued interest must decrement them by the
    ///         principal portion only. Pre-fix they were decremented by the
    ///         interest-inclusive amount, drifting below true outstanding
    ///         principal and freeing phantom borrow-cap headroom.
    function test_Repay_H1_LedgerTracksPrincipalNotInterest() public {
        uint256 pidA = _depositAtom(ALICE, 1000e18);
        vm.prank(ALICE);
        cdp.increaseDebt(pidA, ATOM, 100e18);
        uint256 pidB = _depositAtom(BOB, 1000e18);
        vm.prank(BOB);
        cdp.increaseDebt(pidB, ATOM, 100e18);
        assertEq(cdp.totalBorrowedAgainstAsset(ATOM), 200e18, "principal booked at borrow");

        // Interest accrues on ALICE's position over a year.
        vm.warp(block.timestamp + 365 days);
        cdp.accrue(ALICE, _idArr(pidA));
        uint256 aliceDebt = cdp.positionDebt(pidA);
        assertGt(aliceDebt, 100e18, "interest accrued (debt > principal)");

        // ALICE repays her FULL debt (principal + accrued interest).
        _mintAndApprove(ALICE, aliceDebt);
        vm.prank(ALICE);
        cdp.repay(pidA, ALICE, aliceDebt, ATOM);

        // H1: the borrow ledger falls by PRINCIPAL only (100e18), leaving BOB's
        // 100e18 outstanding. Pre-fix it fell by principal+interest → ~95e18.
        assertEq(cdp.totalBorrowedAgainstAsset(ATOM), 100e18, "H1: ledger tracks principal, not interest");
    }

    // REMEDIATION (Stream 3.D revert): `test_Accrue_RevertWhenFrozen`
    // deleted — the persistent freeze flag is gone.

    // REMEDIATION (revenue-collection port): `test_AccrueGlobal_NoOp_WhenNoElapsed`
    // is deleted along with `accrueGlobal()` itself. There is no longer a
    // global interest accumulator to tick — `Debt.basket.pending_revenue` is
    // booked per-position from `_accruePosition`'s discounted figure, matching
    // Rust (cdp/src/rates.rs:1280/1282). An elapsed-based global tick would
    // double-book against the per-position accrual.

    // -----------------------------------------------------------------
    // SetAffiliate
    // -----------------------------------------------------------------

    function test_SetAffiliate_HappyPath() public {
        uint256 pid = _depositAtom(ALICE, 100e18);
        vm.prank(ALICE);
        cdp.setAffiliate(pid, BOB, 1e16, bytes32("ref"));
        assertEq(cdp.affiliationsLength(pid), 1);
    }

    function test_SetAffiliate_AllowsZeroFee() public {
        // Parity M-2 — Rust allows fee == 0.
        uint256 pid = _depositAtom(ALICE, 100e18);
        vm.prank(ALICE);
        cdp.setAffiliate(pid, BOB, 0, bytes32("free"));
        assertEq(cdp.affiliationsLength(pid), 1);
    }

    function test_SetAffiliate_DedupesByAffiliate() public {
        // Parity M-3 — same affiliate updates the existing entry.
        uint256 pid = _depositAtom(ALICE, 100e18);
        vm.prank(ALICE);
        cdp.setAffiliate(pid, BOB, 1e16, bytes32("a"));
        vm.prank(ALICE);
        cdp.setAffiliate(pid, BOB, 2e16, bytes32("b"));
        assertEq(cdp.affiliationsLength(pid), 1);
    }

    function test_SetAffiliate_RevertOverCap() public {
        uint256 pid = _depositAtom(ALICE, 100e18);
        vm.prank(ALICE);
        vm.expectRevert();
        cdp.setAffiliate(pid, BOB, 6e16, bytes32("ref"));
    }

    function test_SetAffiliate_RevertOverLimit() public {
        uint256 pid = _depositAtom(ALICE, 100e18);
        vm.startPrank(ALICE);
        cdp.setAffiliate(pid, address(0x1), 1e16, bytes32("a"));
        cdp.setAffiliate(pid, address(0x2), 1e16, bytes32("b"));
        cdp.setAffiliate(pid, address(0x3), 1e16, bytes32("c"));
        vm.expectRevert(Cdp.AffiliateLimitReached.selector);
        cdp.setAffiliate(pid, address(0x4), 1e16, bytes32("d"));
        vm.stopPrank();
    }

    function test_SetAffiliate_RevertNotOwner() public {
        uint256 pid = _depositAtom(ALICE, 100e18);
        vm.prank(BOB);
        vm.expectRevert();
        cdp.setAffiliate(pid, BOB, 1e16, bytes32("a"));
    }

    // -----------------------------------------------------------------
    // Affiliate carve on the interest-revenue forward (owner ruling
    // 2026-08-20: borrower affiliates are PAID + POINTED out of the
    // interest slice on repay / closePosition STEP 3.5). The distribute
    // switch is already ON in this harness (basket.distribute_revenue).
    // -----------------------------------------------------------------

    /// @dev Open ALICE's position, borrow, and let a year of interest accrue.
    ///      Returns the pid and ALICE's full (principal + interest) debt, and
    ///      leaves ALICE funded + approved to repay it.
    function _borrowAndAccrue(uint256 principal) internal returns (uint256 pid, uint256 fullDebt) {
        pid = _depositAtom(ALICE, 1000e18);
        vm.prank(ALICE);
        cdp.increaseDebt(pid, ATOM, principal);
        vm.warp(block.timestamp + 365 days);
        cdp.accrue(ALICE, _idArr(pid));
        fullDebt = cdp.positionDebt(pid);
        assertGt(fullDebt, principal, "interest accrued");
        _mintAndApprove(ALICE, fullDebt);
    }

    function test_ForwardInterest_OneAffiliate_3pct() public {
        (uint256 pid, uint256 fullDebt) = _borrowAndAccrue(100e18);
        uint256 interest = fullDebt - 100e18; // principal is burned, only interest forwards

        vm.prank(ALICE);
        cdp.setAffiliate(pid, BOB, 3e16, bytes32("aff")); // 3%

        uint256 bobBefore = cdt.balanceOf(BOB);
        vm.prank(ALICE);
        cdp.repay(pid, ALICE, fullDebt, ATOM);

        uint256 cut = cdt.balanceOf(BOB) - bobBefore;
        uint256 residual = mReserve.recordedRevenue(ATOM);
        // The interest slice splits into the affiliate cut + the revdist residual.
        assertEq(cut + residual, interest, "affiliate cut + residual == interest slice");
        assertEq(cut, (interest * 3e16) / 1e18, "affiliate gets 3% of the interest slice");
        assertEq(residual, interest - cut, "revdist gets the 97% residual");
        assertGt(cut, 0, "affiliate actually paid");
        // The residual CDT actually landed at the RevenueDistributor mock.
        assertEq(cdt.balanceOf(address(mReserve)), residual, "residual CDT delivered to revdist");
    }

    function test_ForwardInterest_ThreeAffiliates_TotalClampedToMax() public {
        // affiliateFeeMax = 5e16 (set in setUp). Three affiliates each at the
        // 5% max, all added in the block of the payment. R77: a period of
        // zero length pays the NEWEST affiliate, so the third takes the 5%
        // and the two before it get 0. (Before R77 the first took the whole
        // cap, in registration order.) The total is still clamped to the max.
        (uint256 pid, uint256 fullDebt) = _borrowAndAccrue(100e18);
        uint256 interest = fullDebt - 100e18;

        address aff2 = address(0xCA2);
        address aff3 = address(0xDA3);
        vm.startPrank(ALICE);
        cdp.setAffiliate(pid, BOB, 5e16, bytes32("a1"));
        cdp.setAffiliate(pid, aff2, 5e16, bytes32("a2"));
        cdp.setAffiliate(pid, aff3, 5e16, bytes32("a3"));
        vm.stopPrank();

        uint256 bobBefore = cdt.balanceOf(BOB);
        uint256 carolBefore = cdt.balanceOf(aff2);
        uint256 daveBefore = cdt.balanceOf(aff3);

        vm.prank(ALICE);
        cdp.repay(pid, ALICE, fullDebt, ATOM);

        uint256 newestCut = cdt.balanceOf(aff3) - daveBefore;
        assertEq(newestCut, (interest * 5e16) / 1e18, "the newest affiliate takes the 5% cap");
        assertEq(cdt.balanceOf(BOB) - bobBefore, 0, "first affiliate gets 0 (replaced)");
        assertEq(cdt.balanceOf(aff2) - carolBefore, 0, "second affiliate gets 0 (replaced)");
        assertEq(mReserve.recordedRevenue(ATOM), interest - newestCut, "revdist gets the 95% residual");
    }

    /// @notice R77 (board Q82): each affiliate takes its fee rate of the
    ///         interest slice for the TIME it was the position's newest
    ///         affiliate since the last payout (Rust `split_affiliate_fee`,
    ///         positions.rs:3822-3849). The port paid every row its full rate
    ///         on every payment, for ever.
    /// @dev    REAL Cdp. Balance deltas. N10 direction: a replaced affiliate
    ///         wants its full rate for ever (the borrower's revenue slice pays
    ///         it), so each cut is pinned exactly and the residual to the
    ///         distributor is pinned as `interest - cuts`.
    function test_R77_ForwardInterest_AffiliatesPaidByTimeAffiliated() public {
        address aff2 = address(0xCA2);
        uint256 t0 = 2_000_000_000;
        vm.warp(t0);
        uint256 pid = _depositAtom(ALICE, 1000e18);
        vm.startPrank(ALICE);
        cdp.increaseDebt(pid, ATOM, 100e18);
        cdp.setAffiliate(pid, BOB, 3e16, bytes32("a1")); // 3 %
        vm.stopPrank();
        vm.warp(t0 + 300 days);
        vm.prank(ALICE);
        cdp.setAffiliate(pid, aff2, 2e16, bytes32("a2")); // 2 %

        // First payment at t0 + 400 d: BOB was the newest for 300 of the 400
        // days, aff2 for 100.
        vm.warp(t0 + 400 days);
        cdp.accrue(ALICE, _idArr(pid));
        uint256 fullDebt = cdp.positionDebt(pid);
        uint256 interest = fullDebt - 100e18;
        assertGt(interest, 0, "interest accrued");
        _mintAndApprove(ALICE, fullDebt);

        uint256 bobBefore = cdt.balanceOf(BOB);
        uint256 aff2Before = cdt.balanceOf(aff2);
        vm.prank(ALICE);
        cdp.repay(pid, ALICE, fullDebt, ATOM);

        uint256 bobCut = cdt.balanceOf(BOB) - bobBefore;
        uint256 aff2Cut = cdt.balanceOf(aff2) - aff2Before;
        assertEq(bobCut, (((interest * 3e16) / 1e18) * 300 days) / 400 days, "BOB: 3 % for 300 of 400 days");
        assertEq(aff2Cut, (((interest * 2e16) / 1e18) * 100 days) / 400 days, "aff2: 2 % for 100 of 400 days");
        assertEq(mReserve.recordedRevenue(ATOM), interest - bobCut - aff2Cut, "the distributor gets the rest");
        assertEq(cdt.balanceOf(address(mReserve)), interest - bobCut - aff2Cut, "and the CDT arrived");
        assertEq(cdp.affiliatePaidAt(pid), t0 + 400 days, "the payout clock moved");
    }

    function test_ForwardInterest_NoAffiliates_FullAmountToRevdist() public {
        (uint256 pid, uint256 fullDebt) = _borrowAndAccrue(100e18);
        uint256 interest = fullDebt - 100e18;

        vm.recordLogs();
        vm.prank(ALICE);
        cdp.repay(pid, ALICE, fullDebt, ATOM);

        // No affiliate row → the whole interest slice goes to revdist, no
        // AffiliateFeePaid emitted (byte-identical to the pre-carve behavior).
        assertEq(mReserve.recordedRevenue(ATOM), interest, "full interest slice to revdist");
        assertEq(cdt.balanceOf(address(mReserve)), interest, "full interest CDT delivered");
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes32 sig = keccak256("AffiliateFeePaid(uint256,address,uint256)");
        for (uint256 i = 0; i < logs.length; ++i) {
            assertTrue(logs[i].topics[0] != sig, "no AffiliateFeePaid without affiliates");
        }
    }

    function test_ForwardInterest_Points_AwardsBorrowerClassCut() public {
        MockCdpPoints pts = new MockCdpPoints();
        vm.prank(OWNER);
        cdp.setPointsSystem(address(pts));

        (uint256 pid, uint256 fullDebt) = _borrowAndAccrue(100e18);
        uint256 interest = fullDebt - 100e18;
        vm.prank(ALICE);
        cdp.setAffiliate(pid, BOB, 3e16, bytes32("aff"));

        vm.prank(ALICE);
        cdp.repay(pid, ALICE, fullDebt, ATOM);

        uint256 expectedCut = (interest * 3e16) / 1e18;
        assertEq(pts.affiliateCalls(), 1, "awardAffiliateFee called once");
        assertEq(pts.lastAffiliate(), BOB);
        assertEq(pts.lastAffiliateValue(), expectedCut, "points value == the affiliate cut");
        assertTrue(
            pts.lastAffiliateClass() == PointsSystem.Class.Borrower, "Borrower class for borrower affiliate"
        );
        assertGt(pts.debtActionCalls(), 0, "onDebtAction hook also fired on repay");
    }

    function test_ForwardInterest_Points_RevertingMockStillPaysAffiliate() public {
        MockCdpPoints pts = new MockCdpPoints();
        pts.setShouldRevert(true); // every points call reverts
        vm.prank(OWNER);
        cdp.setPointsSystem(address(pts));

        (uint256 pid, uint256 fullDebt) = _borrowAndAccrue(100e18);
        uint256 interest = fullDebt - 100e18;
        vm.prank(ALICE);
        cdp.setAffiliate(pid, BOB, 3e16, bytes32("aff"));

        uint256 bobBefore = cdt.balanceOf(BOB);
        // Best-effort points: the reverting hook must NOT brick the repay.
        vm.prank(ALICE);
        cdp.repay(pid, ALICE, fullDebt, ATOM);

        uint256 cut = cdt.balanceOf(BOB) - bobBefore;
        assertEq(cut, (interest * 3e16) / 1e18, "affiliate still paid despite points revert");
        assertEq(pts.affiliateCalls(), 0, "points never recorded (it reverted)");
    }

    function test_ClosePosition_PaysAffiliatesBeforeDeletion() public {
        (uint256 pid, uint256 fullDebt) = _borrowAndAccrue(100e18);
        uint256 interest = fullDebt - 100e18;
        vm.prank(ALICE);
        cdp.setAffiliate(pid, BOB, 3e16, bytes32("aff"));

        uint256 bobBefore = cdt.balanceOf(BOB);
        // Full close (100%): the close's interest slice pays affiliates in
        // STEP 3.5, BEFORE _affiliations is deleted at the end of the close.
        vm.prank(ALICE);
        cdp.closePosition(pid, 1e18, ATOM);

        uint256 cut = cdt.balanceOf(BOB) - bobBefore;
        assertEq(cut, (interest * 3e16) / 1e18, "affiliate paid from the close's interest slice");
        assertEq(mReserve.recordedRevenue(ATOM), interest - cut, "revdist gets the close residual");
        // The position fully closed → affiliations wiped afterward.
        assertEq(cdp.affiliationsLength(pid), 0, "affiliations cleared after full close");
    }

    // -----------------------------------------------------------------
    // Fee-sacrifice on the affiliate carve (owner design 2026-08-20):
    // the affiliate is paid (1 - r) of their cut; the sacrificed share is
    // simply NOT carved and rides the residual to the RevenueDistributor.
    // Points stay on the FULL cut (multiplier applied inside PointsSystem).
    // -----------------------------------------------------------------

    function test_ForwardInterest_AffiliateFullSacrifice_ResidualToRevdist() public {
        MockCdpPoints pts = new MockCdpPoints();
        vm.prank(OWNER);
        cdp.setPointsSystem(address(pts));
        pts.setSacrifice(BOB, PointsSystem.Class.Borrower, 1e18); // r = 100%

        (uint256 pid, uint256 fullDebt) = _borrowAndAccrue(100e18);
        uint256 interest = fullDebt - 100e18;
        vm.prank(ALICE);
        cdp.setAffiliate(pid, BOB, 3e16, bytes32("aff"));

        uint256 bobBefore = cdt.balanceOf(BOB);
        // AffiliateFeePaid reports the actual PAYOUT — 0 at full sacrifice.
        vm.expectEmit(true, true, false, true, address(cdp));
        emit Cdp.AffiliateFeePaid(pid, BOB, 0);
        vm.prank(ALICE);
        cdp.repay(pid, ALICE, fullDebt, ATOM);

        assertEq(cdt.balanceOf(BOB) - bobBefore, 0, "affiliate receives 0 CDT at full sacrifice");
        // The uncarved share rides the residual: revdist gets the FULL slice.
        assertEq(mReserve.recordedRevenue(ATOM), interest, "revdist attributed the full interest");
        assertEq(cdt.balanceOf(address(mReserve)), interest, "full interest CDT delivered");
        // Points still pass the FULL cut.
        uint256 cut = (interest * 3e16) / 1e18;
        assertEq(pts.affiliateCalls(), 1, "award still fires");
        assertEq(pts.lastAffiliateValue(), cut, "points on the FULL cut, not the payout");
        assertTrue(pts.lastAffiliateClass() == PointsSystem.Class.Borrower);
    }

    function test_ForwardInterest_AffiliateHalfSacrifice_SplitsCut() public {
        MockCdpPoints pts = new MockCdpPoints();
        vm.prank(OWNER);
        cdp.setPointsSystem(address(pts));
        pts.setSacrifice(BOB, PointsSystem.Class.Borrower, 5e17); // r = 50%

        (uint256 pid, uint256 fullDebt) = _borrowAndAccrue(100e18);
        uint256 interest = fullDebt - 100e18;
        vm.prank(ALICE);
        cdp.setAffiliate(pid, BOB, 3e16, bytes32("aff"));

        uint256 bobBefore = cdt.balanceOf(BOB);
        vm.prank(ALICE);
        cdp.repay(pid, ALICE, fullDebt, ATOM);

        uint256 cut = (interest * 3e16) / 1e18;
        uint256 payout = cut - (cut * 5e17) / 1e18;
        assertEq(cdt.balanceOf(BOB) - bobBefore, payout, "affiliate paid half the cut");
        assertEq(
            mReserve.recordedRevenue(ATOM), interest - payout, "residual = interest - actual payout"
        );
        assertEq(pts.lastAffiliateValue(), cut, "points on the FULL cut");
    }

    // -----------------------------------------------------------------
    // Setters / config
    // -----------------------------------------------------------------

    function test_Setters_AreOwnerGated() public {
        // Phase O Stream 3.A — the cross-organ setters are gone; only
        // per-asset / per-feature owner paths survive. Test those.
        // Phase O Stream 3.D — the test-compat shims `setBasketFrozen`,
        // `setLentIntoTrancheValue`, and `setLentIntoTrancheView` were
        // deleted (the autonomous-freeze + autonomous tranche-view paths
        // replace them); no owner-gate assertions remain for them.
        vm.prank(BOB);
        vm.expectRevert();
        cdp.registerSupplyCap(ATOM, 1);
        vm.prank(BOB);
        vm.expectRevert();
        cdp.setAssetToken(ATOM, address(0));
    }

    function test_Initialize_RevertsSecondCall() public {
        vm.prank(OWNER);
        vm.expectRevert(MembraneAccessControl.AlreadyInitialized.selector);
        cdp.initialize(
            AUCTION_ADDR,
            address(mEngine),
            address(mDisco),
            address(mockOracle),
            address(mReserve),
            address(mJunior),
            address(mSenior)
        );
    }

    function test_RenounceOwnership_BlocksSetters() public {
        vm.prank(OWNER);
        cdp.renounceOwnership();
        vm.prank(OWNER);
        vm.expectRevert(MembraneAccessControl.NotOwner.selector);
        cdp.setAssetToken(ATOM, address(0));
    }

    function test_RegisterSupplyCap_UpdatesExisting() public {
        vm.prank(OWNER);
        cdp.registerSupplyCap(ATOM, 2_000_000e18);
        _depositAtom(ALICE, 100e18);
    }

    function _executeAfterTimelock(bytes32 fieldId, bytes memory val) internal {
        vm.prank(OWNER);
        cdp.requestConfigChange(fieldId, val);
        skip(MembraneConstants.DEFAULT_TIMELOCK_REQUEST_S + 1);
        cdp.executeConfigChange(fieldId);
    }

    function test_ApplyConfigChange_AllFields() public {
        _executeAfterTimelock(bytes32("cdp.affiliate_fee_max"), abi.encode(uint256(3e16)));
        assertEq(cdp.affiliateFeeMax(), 3e16);

        _executeAfterTimelock(bytes32("cdp.debt_minimum"), abi.encode(uint256(7e18)));
        assertEq(cdp.debtMinimum(), 7e18);

        _executeAfterTimelock(bytes32("cdp.liquidation_stat_limit"), abi.encode(uint256(50)));
        assertEq(cdp.liquidationStatLimit(), 50);
    }

    /// @notice Q58 (owner 2026-11-09): `cdp.liq_fee` is deleted. A request
    ///         for it fails closed at execution, so no governance path can
    ///         re-introduce a protocol liquidation fee on the Cdp.
    function test_Q58_ApplyConfigChange_LiqFeeFieldDeleted() public {
        vm.prank(OWNER);
        cdp.requestConfigChange(bytes32("cdp.liq_fee"), abi.encode(uint256(2e16)));
        vm.warp(block.timestamp + MembraneConstants.DEFAULT_TIMELOCK_REQUEST_S + 1);
        vm.expectRevert(abi.encodeWithSelector(Cdp.UnknownConfigField.selector, bytes32("cdp.liq_fee")));
        cdp.executeConfigChange(bytes32("cdp.liq_fee"));
    }

    function test_ApplyConfigChange_RejectAboveAffiliateCap() public {
        vm.prank(OWNER);
        cdp.requestConfigChange(bytes32("cdp.affiliate_fee_max"), abi.encode(MembraneConstants.MAX_AFFILIATE_FEE + 1));
        vm.warp(block.timestamp + MembraneConstants.DEFAULT_TIMELOCK_REQUEST_S + 1);
        vm.expectRevert();
        cdp.executeConfigChange(bytes32("cdp.affiliate_fee_max"));
    }

    function test_ApplyConfigChange_RejectUnknown() public {
        vm.prank(OWNER);
        cdp.requestConfigChange(bytes32("cdp.unknown"), abi.encode(uint256(0)));
        vm.warp(block.timestamp + MembraneConstants.DEFAULT_TIMELOCK_REQUEST_S + 1);
        vm.expectRevert();
        cdp.executeConfigChange(bytes32("cdp.unknown"));
    }

    // -----------------------------------------------------------------
    // Views
    // -----------------------------------------------------------------

    function test_View_TotalBorrowedAgainst() public {
        uint256 pid = _depositAtom(ALICE, 100e18);
        vm.prank(ALICE);
        cdp.increaseDebt(pid, ATOM, 50e18);
        assertEq(cdp.totalBorrowedAgainst(ATOM), 50e18);
    }

    function test_View_PositionMetadata() public {
        uint256 pid = _depositAtom(ALICE, 100e18);
        (uint256 id, address own,,, uint256 cl, uint256 sl) = cdp.position(pid);
        assertEq(id, pid);
        assertEq(own, ALICE);
        assertEq(cl, 1);
        assertEq(sl, 0);
    }

    function test_View_PositionCollateralValue() public {
        uint256 pid = _depositAtom(ALICE, 100e18);
        uint256 v = cdp.positionCollateralValue(pid);
        // 100e18 ATOM @ $1 == 100e18 in fixed point.
        assertEq(v, 100e18);
    }

    function test_View_BorrowRateDiscount_WithSysd() public {
        assertEq(cdp.borrowRateDiscount(ALICE), 0);
    }

    function test_View_SupplyCapsLength() public {
        assertEq(cdp.supplyCapsLength(), 2);
    }

    // -----------------------------------------------------------------
    // REMEDIATION (Stream 3.D revert): `test_AutonomousFreeze_*` regression
    // tests and the `stdstoreSlot_liqFee` helper that backed them are
    // deleted. The persistent autonomous-freeze flag was an overreach:
    // invariant breaches now revert the current transaction directly via
    // `_assertCollateralRateAlignment`. There is no flag to fire / clear.
    // -----------------------------------------------------------------

    function test_View_PendingRevenue_FromDebtBasket() public {
        // Audit M-1 — `_assertCollateralRateAlignment` must read the
        // live `Debt.basket.pending_revenue`. `accrueGlobal()` is gone; an
        // empty-id `accrue` exercises the same reader path.
        cdp.accrue(address(this), new uint256[](0));
        // The function ran without revert — the reader path works.
    }

    // -----------------------------------------------------------------
    // Phase O Stream 4 / Invariant B — _assertPositionSolventPostOp.
    // -----------------------------------------------------------------

    /// @notice Drop the collateral price BELOW the level that backs the
    ///         pre-existing debt after the mint, then try to mint up to
    ///         the original cap. Invariant B re-derives solvency from
    ///         scratch using the LIVE oracle, so the second mint must
    ///         revert with `PositionUnsolventPostOp` even though the
    ///         mint-time cap was computed against the OLD price.
    function test_InvariantB_PreventsMintWhenSolvencyBreaks() public {
        uint256 pid = _depositAtom(ALICE, 100e18);

        // First mint succeeds at the original price (1e18).
        vm.prank(ALICE);
        cdp.increaseDebt(pid, ATOM, 10e18);

        // Crash the oracle price — collateral now backs ~1/10 of the
        // original debt. Any further mint must surface the breach via
        // Invariant B (the historical max-LTV cached on the position
        // would otherwise mask it).
        mockOracle.setPrice(ATOM, 5e16); // 0.05 — 95% drawdown.

        vm.prank(ALICE);
        vm.expectRevert(); // PositionUnsolventPostOp OR pre-flight InsolventAfterAction
        cdp.increaseDebt(pid, ATOM, 1e18);
    }

    function test_View_AffiliationsLengthZero() public {
        uint256 pid = _depositAtom(ALICE, 100e18);
        assertEq(cdp.affiliationsLength(pid), 0);
    }

    // -----------------------------------------------------------------
    // CdpInternal direct exercise — pure helpers that aren't reached
    // through the main contract surface.
    // -----------------------------------------------------------------

    function test_CdpInternal_FundsAvailableTrue() public pure {
        CdpInternal.CAsset[] memory coll = new CdpInternal.CAsset[](1);
        coll[0].asset_denom = bytes32("X");
        coll[0].asset_amount = 100;
        CdpInternal.Fund[] memory funds = new CdpInternal.Fund[](1);
        funds[0] = CdpInternal.Fund({denom: bytes32("X"), amount: 50});
        assertTrue(CdpInternal.fundsAvailable(coll, funds));
    }

    function test_CdpInternal_FundsAvailableMissing() public pure {
        CdpInternal.CAsset[] memory coll = new CdpInternal.CAsset[](0);
        CdpInternal.Fund[] memory funds = new CdpInternal.Fund[](1);
        funds[0] = CdpInternal.Fund({denom: bytes32("X"), amount: 50});
        assertFalse(CdpInternal.fundsAvailable(coll, funds));
    }

    function test_CdpInternal_FundsAvailableShort() public pure {
        CdpInternal.CAsset[] memory coll = new CdpInternal.CAsset[](1);
        coll[0].asset_denom = bytes32("X");
        coll[0].asset_amount = 10;
        CdpInternal.Fund[] memory funds = new CdpInternal.Fund[](1);
        funds[0] = CdpInternal.Fund({denom: bytes32("X"), amount: 50});
        assertFalse(CdpInternal.fundsAvailable(coll, funds));
    }

    function test_CdpInternal_SatSub() public pure {
        assertEq(CdpInternal.satSub(10, 3), 7);
        assertEq(CdpInternal.satSub(3, 10), 0);
    }

    function test_CdpInternal_MergeFundExisting() public pure {
        CdpInternal.CAsset[] memory coll = new CdpInternal.CAsset[](1);
        coll[0].asset_denom = bytes32("X");
        coll[0].asset_amount = 10;
        CdpInternal.Fund memory f = CdpInternal.Fund({denom: bytes32("X"), amount: 5});
        CdpInternal.CAsset memory cfg;
        CdpInternal.CAsset[] memory next = CdpInternal.mergeFund(coll, f, cfg);
        assertEq(next.length, 1);
        assertEq(next[0].asset_amount, 15);
    }

    function test_CdpInternal_MergeFundAppend() public pure {
        CdpInternal.CAsset[] memory coll = new CdpInternal.CAsset[](0);
        CdpInternal.Fund memory f = CdpInternal.Fund({denom: bytes32("Y"), amount: 5});
        CdpInternal.CAsset memory cfg;
        cfg.asset_denom = bytes32("Y");
        cfg.max_LTV = 5e17;
        CdpInternal.CAsset[] memory next = CdpInternal.mergeFund(coll, f, cfg);
        assertEq(next.length, 1);
        assertEq(next[0].asset_amount, 5);
    }

    function test_CdpInternal_MergeAllFunds() public pure {
        CdpInternal.CAsset[] memory coll = new CdpInternal.CAsset[](0);
        CdpInternal.CAsset[] memory basketAssets = new CdpInternal.CAsset[](2);
        basketAssets[0].asset_denom = bytes32("A");
        basketAssets[0].max_LTV = 5e17;
        basketAssets[1].asset_denom = bytes32("B");
        basketAssets[1].max_LTV = 6e17;
        CdpInternal.Fund[] memory funds = new CdpInternal.Fund[](2);
        funds[0] = CdpInternal.Fund({denom: bytes32("A"), amount: 10});
        funds[1] = CdpInternal.Fund({denom: bytes32("B"), amount: 20});
        CdpInternal.CAsset[] memory next = CdpInternal.mergeAllFunds(coll, funds, basketAssets);
        assertEq(next.length, 2);
    }

    function test_CdpInternal_FindCassetCfgRevert() public {
        vm.expectRevert();
        this._callFindCassetCfg(bytes32("X"));
    }

    function _callFindCassetCfg(bytes32 d) external pure returns (CdpInternal.CAsset memory) {
        CdpInternal.CAsset[] memory basketAssets = new CdpInternal.CAsset[](0);
        return CdpInternal.findCassetCfg(basketAssets, d);
    }

    function test_CdpInternal_SubtractFundMissing() public pure {
        CdpInternal.CAsset[] memory coll = new CdpInternal.CAsset[](0);
        CdpInternal.Fund memory f = CdpInternal.Fund({denom: bytes32("X"), amount: 5});
        CdpInternal.CAsset[] memory next = CdpInternal.subtractFund(coll, f);
        assertEq(next.length, 0);
    }

    function test_CdpInternal_SubtractAllFunds() public pure {
        CdpInternal.CAsset[] memory coll = new CdpInternal.CAsset[](1);
        coll[0].asset_denom = bytes32("X");
        coll[0].asset_amount = 50;
        CdpInternal.Fund[] memory funds = new CdpInternal.Fund[](1);
        funds[0] = CdpInternal.Fund({denom: bytes32("X"), amount: 20});
        CdpInternal.CAsset[] memory next = CdpInternal.subtractAllFunds(coll, funds);
        assertEq(next[0].asset_amount, 30);
    }

    function test_CdpInternal_TotalDebt() public pure {
        CdpInternal.Position memory p;
        p.rate_segments = new CdpInternal.RateSegment[](2);
        p.rate_segments[0].amount = 10;
        p.rate_segments[1].amount = 20;
        p.peg_rate_segments = new CdpInternal.RateSegment[](1);
        p.peg_rate_segments[0].amount = 5;
        p.pending_interest = 3;
        assertEq(CdpInternal.totalPositionDebt(p), 38);
    }

    function test_CdpInternal_AvgMaxLtvZeroCv() public pure {
        CdpInternal.Position memory p;
        uint256[] memory prices = new uint256[](0);
        assertEq(CdpInternal.avgMaxLTV(p, prices), 0);
    }

    function test_CdpInternal_InsolventNoCollatNoDebt() public pure {
        CdpInternal.Position memory p;
        uint256[] memory prices = new uint256[](0);
        assertFalse(CdpInternal.insolvent(p, prices));
    }

    function test_CdpInternal_InsolventNoCollatWithDebt() public pure {
        CdpInternal.Position memory p;
        p.rate_segments = new CdpInternal.RateSegment[](1);
        p.rate_segments[0].amount = 10;
        uint256[] memory prices = new uint256[](0);
        assertTrue(CdpInternal.insolvent(p, prices));
    }

    function test_CdpInternal_CappedCallerFee_NoCap() public pure {
        uint256 capped = CdpInternal.cappedCallerFee(1e16, 0, 100, 1_000_000);
        assertEq(capped, 1e16);
    }

    function test_CdpInternal_CappedCallerFee_Capped() public pure {
        uint256 capped = CdpInternal.cappedCallerFee(1e18, 0, 100, 1);
        assertTrue(capped < 1e18);
    }

    function test_CdpInternal_FindCassetIdxAbsent() public pure {
        CdpInternal.CAsset[] memory coll = new CdpInternal.CAsset[](1);
        coll[0].asset_denom = bytes32("A");
        assertEq(CdpInternal.findCassetIdx(coll, bytes32("B")), type(uint256).max);
    }

    function test_CdpInternal_ComputeBorrowRate() public pure {
        // Smoke-test the rate engine: with zero adaptive rate the
        // function falls back to baseInterestRate (acquisition bump
        // retired — W1 Stage 3, so no per-asset inverse-LTV bump).
        CdpInternal.RatesConfig memory cfg;
        cfg.baseInterestRate = 5e16;
        cfg.maxAdaptiveRate = 1e18;
        cfg.minAdaptiveRate = 0;
        assertEq(CdpInternal.computeBorrowRate(0, cfg), 5e16);
        // A non-zero weighted rate passes through, clamped to [min, max].
        assertEq(CdpInternal.computeBorrowRate(7e17, cfg), 7e17);
    }

    function test_CdpInternal_ApplyDiscount() public pure {
        // 20% discount on 100 → 80.
        assertEq(CdpInternal.applyDiscount(100, 2e17), 80);
        assertEq(CdpInternal.applyDiscount(100, 0), 100);
        assertEq(CdpInternal.applyDiscount(100, 1e18), 0);
    }

    function test_CdpInternal_SegmentInterest() public pure {
        // 100 principal × 10%/yr × half year ≈ 5
        uint256 interest = CdpInternal.segmentInterest(100, 1e17, 31_536_000 / 2);
        assertEq(interest, 5);
    }

    function test_CdpInternal_AssertNoDuplicateFunds() public {
        CdpInternal.Fund[] memory dup = new CdpInternal.Fund[](2);
        dup[0] = CdpInternal.Fund({denom: bytes32("A"), amount: 1});
        dup[1] = CdpInternal.Fund({denom: bytes32("A"), amount: 1});
        vm.expectRevert();
        this._callAssertNoDup(dup);
    }

    function _callAssertNoDup(CdpInternal.Fund[] memory funds) external pure {
        CdpInternal.assertNoDuplicateFunds(funds);
    }

    // -----------------------------------------------------------------
    // HP-41 — voted-supply-cap seam (DiscoCapVoting authorized writer)
    // -----------------------------------------------------------------

    function _capOf(bytes32 denom) internal view returns (uint256) {
        uint256 idx = cdp.supplyCapIndex(denom);
        if (idx == 0) return 0;
        (, uint256 cap,,) = cdp.supplyCaps(idx - 1);
        return cap;
    }

    function test_HP41_setSupplyCapVoter_setOnce() public {
        address voter = address(0xF00D);
        // Non-owner cannot wire.
        vm.expectRevert(MembraneAccessControl.NotOwner.selector);
        cdp.setSupplyCapVoter(voter);

        vm.startPrank(OWNER);
        // Zero rejected.
        vm.expectRevert(MembraneAccessControl.ZeroAddress.selector);
        cdp.setSupplyCapVoter(address(0));
        // First wire sticks.
        cdp.setSupplyCapVoter(voter);
        assertEq(cdp.supplyCapVoter(), voter);
        // Second wire rejected (SET-ONCE).
        vm.expectRevert(Cdp.SupplyCapVoterAlreadyWired.selector);
        cdp.setSupplyCapVoter(address(0xBEEF));
        vm.stopPrank();
    }

    function test_HP41_setVotedSupplyCap_onlyVoter() public {
        address voter = address(this);
        // Unwired: seam reverts (never a silent no-op).
        vm.expectRevert(abi.encodeWithSelector(Cdp.NotSupplyCapVoter.selector, voter));
        cdp.setVotedSupplyCap(ATOM, 500e18);

        vm.prank(OWNER);
        cdp.setSupplyCapVoter(voter);

        // Wired voter upserts the cap without disturbing accounting.
        cdp.setVotedSupplyCap(ATOM, 777e18);
        assertEq(_capOf(ATOM), 777e18, "voter upsert applies");

        // A non-voter is rejected.
        vm.prank(ALICE);
        vm.expectRevert(abi.encodeWithSelector(Cdp.NotSupplyCapVoter.selector, ALICE));
        cdp.setVotedSupplyCap(ATOM, 1e18);
    }

    /// @dev The seam re-checks the OVERFLOW-SANITY bound (defense in depth), not
    ///      an economic ceiling — owner ruling 2026-07-25 dropped the 1e30
    ///      ceiling, so the only value this rejects is one no legitimate vote
    ///      can produce.
    function test_HP41_setVotedSupplyCap_sanityBoundEnforced() public {
        vm.prank(OWNER);
        cdp.setSupplyCapVoter(address(this));

        // At the bound: allowed.
        cdp.setVotedSupplyCap(ATOM, MembraneConstants.SUPPLY_CAP_SANITY_BOUND);
        assertEq(_capOf(ATOM), MembraneConstants.SUPPLY_CAP_SANITY_BOUND);

        // Above the sanity bound: rejected even from the wired voter.
        uint256 over = MembraneConstants.SUPPLY_CAP_SANITY_BOUND + 1;
        vm.expectRevert(
            abi.encodeWithSelector(
                Cdp.SupplyCapAboveSanityBound.selector, over, MembraneConstants.SUPPLY_CAP_SANITY_BOUND
            )
        );
        cdp.setVotedSupplyCap(ATOM, over);

        // A cap far above the OLD 1e30 economic ceiling is now perfectly legal.
        cdp.setVotedSupplyCap(ATOM, 1e33);
        assertEq(_capOf(ATOM), 1e33, "the old economic ceiling no longer binds");
    }
}
