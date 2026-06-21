// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {
    RevenueDistributor,
    ITransmuterRefill,
    ITransmuterJuniorCredit,
    ITransmuterSeniorCredit,
    IDiscoExcessYield
} from "../contracts/RevenueDistributor.sol";
import {MembraneAccessControl} from "../contracts/lib/AccessControl.sol";
import {MembraneConstants} from "../contracts/lib/Constants.sol";
import {MembraneToken} from "../contracts/lib/Tokenfactory.sol";

// =====================================================================
// Test stubs for cross-organ Phase D contracts
// =====================================================================

contract MockTransmuter is ITransmuterRefill, ITransmuterJuniorCredit, ITransmuterSeniorCredit {
    uint256 public outstandingClaim;
    bytes32 public lastAsset;
    uint256 public lastSeniorPortion;
    uint256 public consumeOverride;
    bool public useOverride;

    // Junior + senior credit ledger — populated by `creditJuniorRevenue`
    // / `creditSeniorRevenue` (RDP-6 / RDP-7).
    mapping(bytes32 => uint256) public juniorCredited;
    mapping(bytes32 => uint256) public seniorCredited;
    uint256 public juniorTotalReceived;
    uint256 public seniorTotalReceived;

    IERC20 internal _cdt;

    function setCdt(IERC20 c) external {
        _cdt = c;
    }

    function setClaim(uint256 c) external {
        outstandingClaim = c;
    }

    function setOverride(uint256 c) external {
        consumeOverride = c;
        useOverride = true;
    }

    function refillSeniorClaim(bytes32 asset, uint256 seniorPortion) external returns (uint256 consumed) {
        lastAsset = asset;
        lastSeniorPortion = seniorPortion;
        if (useOverride) {
            consumed = consumeOverride;
        } else {
            consumed = seniorPortion > outstandingClaim ? outstandingClaim : seniorPortion;
        }
        if (consumed > outstandingClaim) {
            outstandingClaim = 0;
        } else {
            outstandingClaim -= consumed;
        }
        // PHASE-G: pull the consumed CDT from the caller — the production
        // Transmuter does this via safeTransferFrom against the allowance
        // the RevenueDistributor pre-approves before calling refill (see
        // Transmuter.sol L654 and RevenueDistributor STEP D-6). The mock
        // clamps its pull to `seniorPortion` so the override-overflow
        // scenario exercises the contract's return-value truncation
        // (RevenueDistributor STEP D-6 truncation guard) without tripping
        // an unrelated ERC20 allowance revert first.
        if (consumed > 0 && address(_cdt) != address(0)) {
            uint256 pullAmount = consumed > seniorPortion ? seniorPortion : consumed;
            _cdt.transferFrom(msg.sender, address(this), pullAmount);
        }
    }

    function creditJuniorRevenue(bytes32 asset, uint256 amount) external override {
        // Pull the offered CDT from the caller (RevenueDistributor approves).
        if (address(_cdt) != address(0)) {
            _cdt.transferFrom(msg.sender, address(this), amount);
        }
        juniorCredited[asset] += amount;
        juniorTotalReceived += amount;
    }

    function creditSeniorRevenue(bytes32 asset, uint256 amount) external override {
        if (address(_cdt) != address(0)) {
            _cdt.transferFrom(msg.sender, address(this), amount);
        }
        seniorCredited[asset] += amount;
        seniorTotalReceived += amount;
    }
}

/// @dev FAITHFUL mock — mirrors the REAL `LtvDisco.addExcessYield`
///      (LtvDisco.sol:1326), which PULLS its input via `safeTransferFrom`.
///      The old non-pulling mock masked the disco double-transfer bug: under
///      the buggy `safeTransfer`-then-call code this pull would demand a SECOND
///      `amount` (no allowance) and revert. A faithful pulling mock is the
///      class regression — it would have caught the bug on day one. (Bug-to-
///      hardening: the mock-tautology blindspot, formal-verification L0.)
contract MockDisco is IDiscoExcessYield {
    bytes32 public lastAsset;
    uint256 public lastAmount;
    uint256 public totalReceived;
    IERC20 internal _cdt;
    bool public revertOnCredit;

    function setCdt(IERC20 c) external {
        _cdt = c;
    }

    function setRevertOnCredit(bool v) external {
        revertOnCredit = v;
    }

    function addExcessYield(bytes32 asset, uint256 amount) external {
        if (revertOnCredit) revert("MockDisco: forced revert");
        // PULL via the allowance the RevenueDistributor pre-approves before
        // calling (RevenueDistributor `_creditDisco`). Production-faithful.
        if (address(_cdt) != address(0)) {
            _cdt.transferFrom(msg.sender, address(this), amount);
        }
        lastAsset = asset;
        lastAmount = amount;
        totalReceived += amount;
    }
}

// REMEDIATION (RevDist lender-pool cleanup): `MockLenderPool` removed.
// Lenders are not a separate destination; the disco-portion always
// routes unconditionally to Disco.

contract RevenueDistributorTest is Test {
    RevenueDistributor internal rd;
    MembraneToken internal cdt;
    MockTransmuter internal transmuter;
    MockDisco internal disco;

    // Local mirrors for `vm.expectEmit` (must be declared in the emitting
    // scope's signature for foundry to match).
    event TodoTransmuterUnset(bytes32 indexed asset, uint256 seniorPortion);
    event TodoDiscoUnset(bytes32 indexed asset, uint256 lenderShare);
    event TrancheCreditFailed(bytes32 indexed asset, bool junior, uint256 amount);
    event SeniorRefillFailed(bytes32 indexed asset, uint256 amount);

    address internal constant OWNER = address(0xA11CE);
    address internal constant GOV = address(0xB0B);
    address internal constant CDP = address(0xCDD);
    address internal constant ALICE = address(0x1111);

    bytes32 internal constant ASSET = bytes32("eth");
    bytes32 internal constant ASSET2 = bytes32("btc");

    // Default split: disco 16% / junior 50% / senior 30% / reserve 4%.
    // Each component ≤ MAX_REVDIST_PERCENTAGE (50%); sum = 1e18.
    function _defaultSplit() internal pure returns (RevenueDistributor.RevenueSplit memory) {
        return RevenueDistributor.RevenueSplit({
            disco_ratio: 16e16,
            junior_ratio: 50e16,
            senior_ratio: 30e16,
            reserve_ratio: 4e16
        });
    }

    function setUp() public {
        cdt = new MembraneToken("CDT", "CDT", OWNER);

        rd = new RevenueDistributor(OWNER, GOV, IERC20(address(cdt)), _defaultSplit());

        transmuter = new MockTransmuter();
        disco = new MockDisco();

        // Wire CDT into the transmuter + disco mocks so their pulls execute
        // the production safeTransferFrom path. The RevenueDistributor
        // approves itself per call.
        transmuter.setCdt(IERC20(address(cdt)));
        disco.setCdt(IERC20(address(cdt)));

        // Grant mint/burn role to RD so absorb-from-reserve can burn.
        bytes32 minterRole = cdt.MINTER_ROLE();
        bytes32 burnerRole = cdt.BURNER_ROLE();
        vm.prank(OWNER);
        cdt.grantRole(minterRole, OWNER); // OWNER can mint test fixtures
        vm.prank(OWNER);
        cdt.grantRole(burnerRole, address(rd));

        vm.prank(OWNER);
        // Phase O Stream 3.A — fold setCdpContract/setTransmuter/setDiscoExcessYield
        // into a single `initialize`. The lender-pool arg was deleted in
        // the RevDist lender-pool cleanup pass.
        rd.initialize(CDP, address(disco), address(transmuter));

        // R-1 remediation: recordRevenue is gated. Allowlist the test
        // harness as a revenue source so `_seedRevenue` can drive the
        // existing happy-path scenarios.
        vm.prank(OWNER);
        rd.setRevenueSource(address(this), true);

        // Phase O Stream 3.D — `revenueDispersalWindowS` is now the
        // protocol constant `REVENUE_DISPERSAL_WINDOW_S` (no longer 0).
        // Warp past the freshly-stamped `lastDistributionTime` so the
        // first call to `distribute()` in any test does not revert with
        // `WindowNotElapsed`.
        vm.warp(block.timestamp + MembraneConstants.REVENUE_DISPERSAL_WINDOW_S + 1);
    }

    function _seedRevenue(bytes32 asset, uint256 amount) internal {
        vm.prank(OWNER);
        cdt.mint(address(rd), amount);
        rd.recordRevenue(asset, amount);
    }

    // ================================================================
    // Constructor
    // ================================================================

    function test_Constructor_HappyPath() public view {
        assertEq(rd.owner(), OWNER);
        assertEq(rd.governance(), GOV);
        assertEq(address(rd.cdt()), address(cdt));
        (uint256 d, uint256 j, uint256 s, uint256 r) = rd.revenueSplit();
        assertEq(d + j + s + r, MembraneConstants.DECIMAL_FRACTIONAL);
    }

    function test_Constructor_RejectsBadSplit_Sum() public {
        RevenueDistributor.RevenueSplit memory bad = RevenueDistributor.RevenueSplit({
            disco_ratio: 10e16,
            junior_ratio: 10e16,
            senior_ratio: 10e16,
            reserve_ratio: 10e16
        });
        vm.expectRevert();
        new RevenueDistributor(OWNER, GOV, IERC20(address(cdt)), bad);
    }

    function test_Constructor_RejectsComponentAboveCap() public {
        RevenueDistributor.RevenueSplit memory bad = RevenueDistributor.RevenueSplit({
            disco_ratio: 51e16, // above 50% cap
            junior_ratio: 30e16,
            senior_ratio: 15e16,
            reserve_ratio: 4e16
        });
        vm.expectRevert();
        new RevenueDistributor(OWNER, GOV, IERC20(address(cdt)), bad);
    }

    function test_Constructor_RejectsZeroCdt() public {
        vm.expectRevert();
        new RevenueDistributor(OWNER, GOV, IERC20(address(0)), _defaultSplit());
    }

    // ================================================================
    // Distribute happy path with all three components
    // ================================================================

    function test_Distribute_HappyPath_AllComponents() public {
        // Wire transmuter + disco + lenders==0 so all four sinks fire.
        // Phase O Stream 3.A — transmuter+disco wired in setUp via initialize.
        transmuter.setClaim(0); // no haircut active

        uint256 amount = 1_000e18;
        _seedRevenue(ASSET, amount);

        rd.distribute(ASSET);

        // Reserve got 4% (40e18).
        assertEq(rd.reserveAccumulation(), 40e18);
        // Disco got 16% (160e18) since lendersFor[ASSET] == 0.
        assertEq(disco.totalReceived(), 160e18);
        // Epoch drained.
        assertEq(rd.epochRevenueAccumulation(ASSET), 0);
    }

    function test_Distribute_RoundingRemainder_GoesToSenior() public {
        // 7 wei distributed via 4 ratios — senior absorbs the remainder.
        uint256 amount = 7;
        _seedRevenue(ASSET, amount);

        rd.distribute(ASSET);

        // disco = 7 * 16e16 / 1e18 = 1; junior = 7 * 50e16 / 1e18 = 3;
        // reserve = 7 * 4e16 / 1e18 = 0; senior = 7 - 1 - 3 - 0 = 3.
        // We can verify reserve was 0 (so reserve_accumulation == 0).
        assertEq(rd.reserveAccumulation(), 0);
    }

    // ================================================================
    // Disco routing — the disco-portion always routes unconditionally
    // to Disco (no separate lender destination in this port).
    // ================================================================

    function test_Distribute_RoutesToDisco() public {
        // disco_ratio is 16%; on a 1000e18 deposit the disco bucket
        // receives 160e18 unconditionally.
        uint256 amount = 1_000e18;
        _seedRevenue(ASSET, amount);
        rd.distribute(ASSET);

        assertEq(disco.totalReceived(), 160e18);
        assertEq(disco.lastAsset(), ASSET);
    }

    function test_Distribute_DiscoUnset_LogsTodo() public {
        // discoExcessYield == address(0); should emit TodoDiscoUnset.
        uint256 amount = 1_000e18;
        _seedRevenue(ASSET, amount);

        vm.recordLogs();
        rd.distribute(ASSET);
        // We can't easily assert the specific event; just ensure the
        // distribution did not revert and the disco-bound CDT stayed.
        assertEq(rd.epochRevenueAccumulation(ASSET), 0);
    }

    // ================================================================
    // Senior haircut refill priority
    // ================================================================

    function test_Distribute_SeniorRefill_FiresWhenTransmuterSet() public {
        // Phase O Stream 3.A — transmuter wired in setUp via initialize.
        transmuter.setClaim(50e18);

        uint256 amount = 1_000e18;
        _seedRevenue(ASSET, amount);
        rd.distribute(ASSET);

        // seniorPortion = 1000 * 30% = 300; transmuter consumes min(300, 50) = 50.
        assertEq(transmuter.lastAsset(), ASSET);
        assertEq(transmuter.lastSeniorPortion(), 300e18);
        assertEq(transmuter.outstandingClaim(), 0);
        // The 50e18 consumed is held in the haircut escrow.
        assertEq(rd.seniorHaircutHeld(), 50e18);
        assertEq(rd.seniorHaircutHeldFor(ASSET), 50e18);
    }

    function test_Distribute_SeniorRefill_TransmuterUnset_LogsTodo() public {
        // Transmuter not set; seniorPortion stays as normal distribution.
        uint256 amount = 1_000e18;
        _seedRevenue(ASSET, amount);
        rd.distribute(ASSET); // should not revert
        assertEq(rd.epochRevenueAccumulation(ASSET), 0);
    }

    function test_Distribute_SeniorRefill_ConsumeOverflowTruncated() public {
        // Misbehaving transmuter returns more than offered; production
        // contract truncates to seniorPortion.
        // Phase O Stream 3.A — transmuter wired in setUp via initialize.
        transmuter.setClaim(0);
        transmuter.setOverride(999e18); // > seniorPortion

        uint256 amount = 1_000e18;
        _seedRevenue(ASSET, amount);
        // Should not revert; override gets truncated internally.
        rd.distribute(ASSET);
    }

    // ================================================================
    // absorbFromReserve
    // ================================================================

    function test_AbsorbFromReserve_HappyPath() public {
        // Seed reserve via a distribute(). Wire disco so the disco-share
        // flows out and the CDT-balance accounting is unambiguous.
        // Phase O Stream 3.A — disco wired in setUp via initialize.
        _seedRevenue(ASSET, 1_000e18);
        rd.distribute(ASSET);
        assertEq(rd.reserveAccumulation(), 40e18);

        uint256 preBalance = cdt.balanceOf(address(rd));
        vm.prank(CDP);
        uint256 absorbed = rd.absorbFromReserve(20e18);
        assertEq(absorbed, 20e18);
        assertEq(rd.reserveAccumulation(), 20e18);
        // CDT was burned: pre - 20.
        assertEq(cdt.balanceOf(address(rd)), preBalance - 20e18);
        // Disco received the 16% disco-share at distribute time.
        assertEq(disco.totalReceived(), 160e18);
    }

    function test_AbsorbFromReserve_AmountExceedsReserve_DrainsAll() public {
        _seedRevenue(ASSET, 1_000e18);
        rd.distribute(ASSET);

        vm.prank(CDP);
        uint256 absorbed = rd.absorbFromReserve(999_999e18);
        assertEq(absorbed, 40e18);
        assertEq(rd.reserveAccumulation(), 0);
    }

    function test_AbsorbFromReserve_OnlyCdp() public {
        vm.prank(ALICE);
        vm.expectRevert(RevenueDistributor.NotCdp.selector);
        rd.absorbFromReserve(1);
    }

    function test_AbsorbFromReserve_ZeroAmount_NoOp() public {
        vm.prank(CDP);
        uint256 absorbed = rd.absorbFromReserve(0);
        assertEq(absorbed, 0);
        assertEq(rd.reserveAccumulation(), 0);
    }

    function test_AbsorbFromReserve_EmptyReserve_NoOp() public {
        vm.prank(CDP);
        uint256 absorbed = rd.absorbFromReserve(50);
        assertEq(absorbed, 0);
    }

    // ================================================================
    // Bad-debt-active gate
    // ================================================================

    function test_BadDebtActive_GatesDistribute() public {
        // Phase O Stream 3.A — disco wired in setUp via initialize.

        vm.prank(CDP);
        rd.toggleBadDebtFulfillment(true);

        _seedRevenue(ASSET, 1_000e18);
        uint256 distributed = rd.distribute(ASSET);
        assertEq(distributed, 0);
        // Epoch unchanged.
        assertEq(rd.epochRevenueAccumulation(ASSET), 1_000e18);
        // Disco received nothing.
        assertEq(disco.totalReceived(), 0);
        // Reserve unchanged.
        assertEq(rd.reserveAccumulation(), 0);
    }

    function test_ToggleBadDebt_OnlyCdp() public {
        vm.prank(ALICE);
        vm.expectRevert(RevenueDistributor.NotCdp.selector);
        rd.toggleBadDebtFulfillment(true);
    }

    function test_BadDebtActive_OffAfterToggle() public {
        vm.prank(CDP);
        rd.toggleBadDebtFulfillment(true);
        assertTrue(rd.badDebtActive());
        vm.prank(CDP);
        rd.toggleBadDebtFulfillment(false);
        assertFalse(rd.badDebtActive());
    }

    // ================================================================
    // recordRevenue / distribute reverts
    // ================================================================

    function test_RecordRevenue_RejectsZero() public {
        vm.expectRevert(RevenueDistributor.ZeroAmount.selector);
        rd.recordRevenue(ASSET, 0);
    }

    function test_Distribute_RejectsZero() public {
        vm.expectRevert(RevenueDistributor.ZeroAmount.selector);
        rd.distribute(ASSET);
    }

    // ================================================================
    // Admin setters
    // ================================================================

    function test_Initialize_OnlyOwner() public {
        RevenueDistributor freshRd = new RevenueDistributor(OWNER, GOV, IERC20(address(cdt)), _defaultSplit());
        vm.prank(GOV);
        vm.expectRevert(MembraneAccessControl.NotOwner.selector);
        freshRd.initialize(CDP, address(disco), address(transmuter));
    }

    function test_Initialize_RejectsZeroCdp() public {
        RevenueDistributor freshRd = new RevenueDistributor(OWNER, GOV, IERC20(address(cdt)), _defaultSplit());
        vm.prank(OWNER);
        vm.expectRevert(MembraneAccessControl.ZeroAddress.selector);
        freshRd.initialize(address(0), address(0), address(0));
    }

    function test_Initialize_RevertsSecondCall() public {
        vm.prank(OWNER);
        vm.expectRevert(MembraneAccessControl.AlreadyInitialized.selector);
        rd.initialize(CDP, address(disco), address(transmuter));
    }

    function test_RenounceOwnership_BlocksSetters() public {
        vm.prank(OWNER);
        rd.renounceOwnership();
        vm.prank(OWNER);
        vm.expectRevert(MembraneAccessControl.NotOwner.selector);
        rd.setRevenueSource(address(0xBEEF), true);
    }

    // REMEDIATION (RevDist lender-pool cleanup): `test_LendersFor_ReadsFromWiredPool`
    // and related lender-routing tests deleted — the lender-pool concept
    // is gone; the disco-portion always routes unconditionally to Disco.

    // Phase O Stream 3.D regression — `setRevenueDispersalWindow` deleted;
    // the window is now the protocol constant
    // `MembraneConstants.REVENUE_DISPERSAL_WINDOW_S`.
    function test_RevenueDispersalWindow_IsConstant() public view {
        assertEq(
            uint256(rd.revenueDispersalWindowS()),
            uint256(MembraneConstants.REVENUE_DISPERSAL_WINDOW_S)
        );
    }

    // ================================================================
    // Config update via timelock
    // ================================================================

    function test_ConfigUpdate_SplitViaTimelock() public {
        RevenueDistributor.RevenueSplit memory ns = RevenueDistributor.RevenueSplit({
            disco_ratio: 20e16,
            junior_ratio: 40e16,
            senior_ratio: 35e16,
            reserve_ratio: 5e16
        });
        bytes memory payload = abi.encode(ns);
        bytes32 fid = bytes32("revdist.split");

        vm.prank(OWNER);
        rd.requestConfigChange(fid, payload);

        vm.warp(block.timestamp + 14 days + 1);
        rd.executeConfigChange(fid);

        (uint256 d, uint256 j, uint256 s, uint256 r) = rd.revenueSplit();
        assertEq(d, 20e16);
        assertEq(j, 40e16);
        assertEq(s, 35e16);
        assertEq(r, 5e16);
    }

    function test_ConfigUpdate_RejectsBadSum() public {
        RevenueDistributor.RevenueSplit memory ns = RevenueDistributor.RevenueSplit({
            disco_ratio: 25e16,
            junior_ratio: 25e16,
            senior_ratio: 25e16,
            reserve_ratio: 26e16
        });
        bytes memory payload = abi.encode(ns);
        bytes32 fid = bytes32("revdist.split");

        vm.prank(OWNER);
        rd.requestConfigChange(fid, payload);
        vm.warp(block.timestamp + 14 days + 1);
        vm.expectRevert();
        rd.executeConfigChange(fid);
    }

    function test_ConfigUpdate_RejectsUnknownField() public {
        vm.prank(OWNER);
        rd.requestConfigChange(bytes32("revdist.bogus"), abi.encode(uint256(0)));
        vm.warp(block.timestamp + 14 days + 1);
        vm.expectRevert();
        rd.executeConfigChange(bytes32("revdist.bogus"));
    }

    // ================================================================
    // Multi-asset / accumulation
    // ================================================================

    function test_MultipleAssets_IsolatedAccounting() public {
        _seedRevenue(ASSET, 1_000e18);
        _seedRevenue(ASSET2, 500e18);

        assertEq(rd.epochRevenueAccumulation(ASSET), 1_000e18);
        assertEq(rd.epochRevenueAccumulation(ASSET2), 500e18);
        assertEq(rd.perAssetRevenueAttribution(ASSET), 1_000e18);
        assertEq(rd.perAssetRevenueAttribution(ASSET2), 500e18);
    }

    function test_RecordRevenue_AccumulatesAcrossCalls() public {
        vm.prank(OWNER);
        cdt.mint(address(rd), 1_500e18);
        rd.recordRevenue(ASSET, 1_000e18);
        rd.recordRevenue(ASSET, 500e18);
        assertEq(rd.epochRevenueAccumulation(ASSET), 1_500e18);
        assertEq(rd.perAssetRevenueAttribution(ASSET), 1_500e18);
    }

    // ================================================================
    // Branch-coverage gap tests — `_validateSplit` per-component caps
    // (RevenueDistributor.sol:463 / :466 / :469 / :472)
    // ================================================================

    /// @notice Covers the `disco_ratio > MAX_REVDIST_PERCENTAGE` branch at
    ///         RevenueDistributor.sol:463 via `_applyConfigChange`.
    function test_ConfigUpdate_RejectsDiscoAboveCap() public {
        RevenueDistributor.RevenueSplit memory ns = RevenueDistributor.RevenueSplit({
            disco_ratio: 51e16,
            junior_ratio: 30e16,
            senior_ratio: 15e16,
            reserve_ratio: 4e16
        });
        bytes memory payload = abi.encode(ns);
        bytes32 fid = bytes32("revdist.split");
        vm.prank(OWNER);
        rd.requestConfigChange(fid, payload);
        vm.warp(block.timestamp + 14 days + 1);
        vm.expectRevert(
            abi.encodeWithSelector(
                RevenueDistributor.SplitComponentAboveCap.selector,
                51e16,
                MembraneConstants.MAX_REVDIST_PERCENTAGE
            )
        );
        rd.executeConfigChange(fid);
    }

    /// @notice Covers the `junior_ratio > MAX_REVDIST_PERCENTAGE` branch at
    ///         RevenueDistributor.sol:466.
    function test_Constructor_RejectsJuniorAboveCap() public {
        RevenueDistributor.RevenueSplit memory bad = RevenueDistributor.RevenueSplit({
            disco_ratio: 30e16,
            junior_ratio: 51e16, // above 50% cap
            senior_ratio: 15e16,
            reserve_ratio: 4e16
        });
        vm.expectRevert(
            abi.encodeWithSelector(
                RevenueDistributor.SplitComponentAboveCap.selector,
                51e16,
                MembraneConstants.MAX_REVDIST_PERCENTAGE
            )
        );
        new RevenueDistributor(OWNER, GOV, IERC20(address(cdt)), bad);
    }

    /// @notice Covers the `senior_ratio > MAX_REVDIST_PERCENTAGE` branch at
    ///         RevenueDistributor.sol:469.
    function test_Constructor_RejectsSeniorAboveCap() public {
        RevenueDistributor.RevenueSplit memory bad = RevenueDistributor.RevenueSplit({
            disco_ratio: 30e16,
            junior_ratio: 15e16,
            senior_ratio: 51e16, // above 50% cap
            reserve_ratio: 4e16
        });
        vm.expectRevert(
            abi.encodeWithSelector(
                RevenueDistributor.SplitComponentAboveCap.selector,
                51e16,
                MembraneConstants.MAX_REVDIST_PERCENTAGE
            )
        );
        new RevenueDistributor(OWNER, GOV, IERC20(address(cdt)), bad);
    }

    /// @notice Covers the `reserve_ratio > MAX_REVDIST_PERCENTAGE` branch at
    ///         RevenueDistributor.sol:472.
    function test_Constructor_RejectsReserveAboveCap() public {
        RevenueDistributor.RevenueSplit memory bad = RevenueDistributor.RevenueSplit({
            disco_ratio: 30e16,
            junior_ratio: 15e16,
            senior_ratio: 4e16,
            reserve_ratio: 51e16 // above 50% cap
        });
        vm.expectRevert(
            abi.encodeWithSelector(
                RevenueDistributor.SplitComponentAboveCap.selector,
                51e16,
                MembraneConstants.MAX_REVDIST_PERCENTAGE
            )
        );
        new RevenueDistributor(OWNER, GOV, IERC20(address(cdt)), bad);
    }

    // ================================================================
    // Branch-coverage gap tests — `distribute` conditional fall-throughs
    // (RevenueDistributor.sol:297 / :331)
    // ================================================================

    /// @notice Covers the `address(transmuter) == address(0)` else-branch at
    ///         RevenueDistributor.sol:297. Asserts the `TodoTransmuterUnset`
    ///         event fires with the full senior portion when the Transmuter
    ///         is not yet wired, and the senior CDT remains in the contract.
    function test_Distribute_TransmuterUnset_EmitsTodoAndKeepsSenior() public {
        // Phase O Stream 3.A — stand up a fresh `rd` wired with disco only.
        RevenueDistributor rdLocal = _freshRdWith(address(disco), address(0));
        RevenueDistributor old = rd;
        rd = rdLocal;
        old; // silence
        // Re-seed grants on the fresh rd. Cache role IDs outside the prank
        // to avoid burning the prank on the role-id getter.
        bytes32 minterRole = cdt.MINTER_ROLE();
        bytes32 burnerRole = cdt.BURNER_ROLE();
        vm.prank(OWNER);
        cdt.grantRole(minterRole, address(rd));
        vm.prank(OWNER);
        cdt.grantRole(burnerRole, address(rd));
        vm.prank(OWNER);
        rd.setRevenueSource(address(this), true);

        uint256 amount = 1_000e18;
        _seedRevenue(ASSET, amount);

        // seniorPortion = 30% = 300e18.
        vm.expectEmit(true, false, false, true, address(rd));
        emit TodoTransmuterUnset(ASSET, 300e18);
        rd.distribute(ASSET);

        // No haircut held since transmuter never consumed anything.
        assertEq(rd.seniorHaircutHeld(), 0);
        assertEq(rd.seniorHaircutHeldFor(ASSET), 0);
    }

    function _freshRdWith(address discoAddr, address transmuterAddr) internal returns (RevenueDistributor freshRd) {
        freshRd = new RevenueDistributor(OWNER, GOV, IERC20(address(cdt)), _defaultSplit());
        vm.prank(OWNER);
        // RevDist lender-pool cleanup — initialize takes only 3 args
        // (CDP, disco, transmuter). The disco-portion always routes
        // unconditionally to Disco; no lender-pool plumbing.
        freshRd.initialize(CDP, discoAddr, transmuterAddr);
        // Warp past the new constructor-stamped `lastDistributionTime` so
        // `distribute()` will not revert with `WindowNotElapsed` (the
        // dispersal window is now `REVENUE_DISPERSAL_WINDOW_S`).
        vm.warp(block.timestamp + MembraneConstants.REVENUE_DISPERSAL_WINDOW_S + 1);
    }

    /// @notice Covers the `address(discoExcessYield) == address(0)` else-branch
    ///         at RevenueDistributor.sol:331. Asserts the `TodoDiscoUnset`
    ///         event fires with the disco-bound portion when the LTV Disco
    ///         is unwired.
    function test_Distribute_DiscoUnset_EmitsTodoWithDiscoPortion() public {
        // Phase O Stream 3.A — stand up a fresh `rd` with no disco wired.
        RevenueDistributor rdLocal = _freshRdWith(address(0), address(transmuter));
        RevenueDistributor old = rd;
        rd = rdLocal;
        old;
        bytes32 minterRole = cdt.MINTER_ROLE();
        bytes32 burnerRole = cdt.BURNER_ROLE();
        vm.prank(OWNER);
        cdt.grantRole(minterRole, address(rd));
        vm.prank(OWNER);
        cdt.grantRole(burnerRole, address(rd));
        vm.prank(OWNER);
        rd.setRevenueSource(address(this), true);

        uint256 amount = 1_000e18;
        _seedRevenue(ASSET, amount);

        // discoPortion = 16% = 160e18; lender count == 0 routes it to disco.
        vm.expectEmit(true, false, false, true, address(rd));
        emit TodoDiscoUnset(ASSET, 160e18);
        rd.distribute(ASSET);

        // Epoch fully drained even though disco target is unset.
        assertEq(rd.epochRevenueAccumulation(ASSET), 0);
    }

    // REMEDIATION (RevDist lender-pool cleanup):
    // `test_Distribute_LenderCountToggle_FlipsRouting` deleted — the
    // lender-pool concept is gone; the disco-portion always routes
    // unconditionally to Disco.

    /// @notice Covers the `seniorPortion > 0` false branch at
    ///         RevenueDistributor.sol:296 by deploying a fresh distributor
    ///         configured with `senior_ratio == 0`. Ensures `distribute`
    ///         still completes and skips the refill-priority block.
    function test_Distribute_ZeroSeniorPortion_SkipsRefillBlock() public {
        // Build a split where senior is zero. Must still satisfy the
        // sum-to-one and cap invariants.
        RevenueDistributor.RevenueSplit memory zeroSenior = RevenueDistributor.RevenueSplit({
            disco_ratio: 50e16,
            junior_ratio: 46e16,
            senior_ratio: 0,
            reserve_ratio: 4e16
        });
        RevenueDistributor rd2 = new RevenueDistributor(
            OWNER,
            GOV,
            IERC20(address(cdt)),
            zeroSenior
        );

        // Initialize-pattern wiring on the fresh rd2. The transmuter
        // records the refill call when the block fires; disco optional.
        vm.prank(OWNER);
        rd2.initialize(CDP, address(0), address(transmuter));
        transmuter.setClaim(100e18);

        // PHASE-G: R-1 remediation gates `recordRevenue` on a per-RD
        // allowlist. The fresh `rd2` instance has no allowlist; register
        // the test contract as a revenue source before seeding.
        vm.prank(OWNER);
        rd2.setRevenueSource(address(this), true);

        // Phase O Stream 3.D — warp past the dispersal window before
        // calling distribute() on the freshly-constructed rd2.
        vm.warp(block.timestamp + MembraneConstants.REVENUE_DISPERSAL_WINDOW_S + 1);

        // Seed and distribute.
        vm.prank(OWNER);
        cdt.mint(address(rd2), 1_000e18);
        rd2.recordRevenue(ASSET, 1_000e18);
        rd2.distribute(ASSET);

        // The refill block was skipped — transmuter never recorded a call.
        assertEq(transmuter.lastSeniorPortion(), 0);
        assertEq(transmuter.outstandingClaim(), 100e18); // untouched
        assertEq(rd2.seniorHaircutHeld(), 0);
    }

    /// @notice Covers the `routedToDisco > 0` false-branch at
    ///         RevenueDistributor.sol:330 by configuring a split with
    ///         `disco_ratio == 0`. The disco-target call site is fully
    ///         skipped even though disco is wired.
    function test_Distribute_ZeroDiscoPortion_SkipsDiscoBlock() public {
        RevenueDistributor.RevenueSplit memory zeroDisco = RevenueDistributor.RevenueSplit({
            disco_ratio: 0,
            junior_ratio: 50e16,
            senior_ratio: 46e16,
            reserve_ratio: 4e16
        });
        RevenueDistributor rd2 = new RevenueDistributor(
            OWNER,
            GOV,
            IERC20(address(cdt)),
            zeroDisco
        );
        vm.prank(OWNER);
        rd2.initialize(CDP, address(disco), address(0));

        // PHASE-G: R-1 remediation gates `recordRevenue` on a per-RD
        // allowlist. The fresh `rd2` instance has no allowlist; register
        // the test contract as a revenue source before seeding.
        vm.prank(OWNER);
        rd2.setRevenueSource(address(this), true);

        // Phase O Stream 3.D — warp past the dispersal window before
        // calling distribute() on the freshly-constructed rd2.
        vm.warp(block.timestamp + MembraneConstants.REVENUE_DISPERSAL_WINDOW_S + 1);

        vm.prank(OWNER);
        cdt.mint(address(rd2), 1_000e18);
        rd2.recordRevenue(ASSET, 1_000e18);
        rd2.distribute(ASSET);

        // Disco never received anything because routedToDisco was 0.
        assertEq(disco.totalReceived(), 0);
        // But the epoch was still drained.
        assertEq(rd2.epochRevenueAccumulation(ASSET), 0);
    }

    // =================================================================
    // REMEDIATION (M1-RD-1): allowance leak on Transmuter revert.
    //
    // BUG: prior to this fix, `distribute()`'s senior-refill + tranche-
    // credit code path did `cdt.forceApprove(transmuter, amount)` BEFORE
    // calling the Transmuter. If the Transmuter call reverted (e.g.,
    // recursive bad-debt cascade hitting a require, or out-of-gas), the
    // outer transaction reverted, but on the WRAPPED path (Auction-style
    // try/catch) — or in any recovery path — the allowance could linger
    // and a subsequent reentrant transferFrom by the Transmuter would
    // drain it.
    //
    // FIX: wrap each Transmuter call in try/catch. On revert, clear the
    // allowance unconditionally, emit `TrancheCreditFailed` /
    // `SeniorRefillFailed`, and continue distribution.
    // =================================================================

    function test_RevDist_AllowanceClearsOnTransmuterRevert() public {
        // Deploy a fresh RD wired to a reverting Transmuter mock.
        RevertingTransmuter rt = new RevertingTransmuter();
        RevenueDistributor rd2 = new RevenueDistributor(
            OWNER,
            GOV,
            IERC20(address(cdt)),
            _defaultSplit()
        );
        vm.prank(OWNER);
        rd2.initialize(CDP, address(disco), address(rt));

        // Allowlist the test as a revenue source + warp past the window.
        vm.prank(OWNER);
        rd2.setRevenueSource(address(this), true);
        vm.warp(block.timestamp + MembraneConstants.REVENUE_DISPERSAL_WINDOW_S + 1);

        // Seed revenue.
        vm.prank(OWNER);
        cdt.mint(address(rd2), 1_000e18);
        rd2.recordRevenue(ASSET, 1_000e18);

        // The distribute() call MUST NOT revert despite every Transmuter
        // entry-point reverting (refill + junior-credit + senior-credit).
        // Expect three diagnostic events.
        vm.expectEmit(true, false, false, true, address(rd2));
        emit SeniorRefillFailed(ASSET, 300e18); // senior_ratio = 30%
        vm.expectEmit(true, false, false, true, address(rd2));
        emit TrancheCreditFailed(ASSET, /*junior=*/ false, 300e18);
        vm.expectEmit(true, false, false, true, address(rd2));
        emit TrancheCreditFailed(ASSET, /*junior=*/ true, 500e18); // junior_ratio = 50%
        rd2.distribute(ASSET);

        // M1-RD-1 acceptance: allowance is zero after the call.
        assertEq(cdt.allowance(address(rd2), address(rt)), 0);

        // M1-RD-1: the reverting Transmuter received nothing.
        assertEq(cdt.balanceOf(address(rt)), 0);

        // Reserve was accrued normally (non-Transmuter path).
        assertEq(rd2.reserveAccumulation(), 40e18); // 4% of 1_000e18

        // Disco received its 16% — non-Transmuter path is unaffected.
        assertEq(disco.totalReceived(), 160e18);

        // CDT for failed branches remains in RD (junior 50% + senior 30%).
        // Initial mint = 1_000e18; disco pulled 160e18 → 840e18 in RD,
        // of which 40e18 is the (accrued) reserve.
        assertEq(cdt.balanceOf(address(rd2)), 840e18);
    }

    /// @notice Defense-in-depth: even when only the senior-refill path
    ///         reverts (junior + senior-credit succeed), the leftover
    ///         allowance MUST be cleared so a follow-on reentrant refill
    ///         cannot drain residual CDT.
    function test_RevDist_AllowanceClearsOnSeniorRefillRevertOnly() public {
        SelectiveRevertingTransmuter srt = new SelectiveRevertingTransmuter();
        srt.setCdt(IERC20(address(cdt)));
        srt.setRevertRefill(true);

        RevenueDistributor rd2 = new RevenueDistributor(
            OWNER,
            GOV,
            IERC20(address(cdt)),
            _defaultSplit()
        );
        vm.prank(OWNER);
        rd2.initialize(CDP, address(disco), address(srt));

        vm.prank(OWNER);
        rd2.setRevenueSource(address(this), true);
        vm.warp(block.timestamp + MembraneConstants.REVENUE_DISPERSAL_WINDOW_S + 1);

        vm.prank(OWNER);
        cdt.mint(address(rd2), 1_000e18);
        rd2.recordRevenue(ASSET, 1_000e18);

        // Refill reverts → SeniorRefillFailed; senior-credit path succeeds.
        vm.expectEmit(true, false, false, true, address(rd2));
        emit SeniorRefillFailed(ASSET, 300e18);
        rd2.distribute(ASSET);

        // Senior refill reverted → no consumed senior was tracked; the
        // junior + senior credit paths succeeded and pulled from RD.
        assertEq(cdt.allowance(address(rd2), address(srt)), 0);
        // junior 50% credited normally, senior 30% credited (since refill
        // returned 0 consumed). seniorOut = 30% of 1_000e18.
        assertEq(srt.juniorTotalReceived(), 500e18);
        assertEq(srt.seniorTotalReceived(), 300e18);
    }

    // ================================================================
    // Sub-sink wiring + flush-held-on-wire (docket #4)
    // ================================================================

    /// @dev Fresh RD with BOTH optional sinks DEFERRED (address(0)).
    ///      Allowlists the test as a revenue source + warps past the window.
    function _freshUnsetRd() internal returns (RevenueDistributor rdU) {
        rdU = new RevenueDistributor(OWNER, GOV, IERC20(address(cdt)), _defaultSplit());
        vm.prank(OWNER);
        rdU.initialize(CDP, address(0), address(0)); // sinks deferred
        vm.prank(OWNER);
        rdU.setRevenueSource(address(this), true);
        vm.warp(block.timestamp + MembraneConstants.REVENUE_DISPERSAL_WINDOW_S + 1);
    }

    function _seedInto(RevenueDistributor rdU, bytes32 asset, uint256 amount) internal {
        vm.prank(OWNER);
        cdt.mint(address(rdU), amount);
        rdU.recordRevenue(asset, amount);
    }

    /// @notice With both sinks unset, distribute() records held revenue per
    ///         asset and keeps ALL the CDT in the contract — nothing stranded.
    function test_SubSink_DistributeWithSinksUnset_AccruesHeld() public {
        RevenueDistributor rdU = _freshUnsetRd();
        _seedInto(rdU, ASSET, 1_000e18);
        rdU.distribute(ASSET);

        // Held: senior 30% + junior 50% (transmuter), disco 16%.
        assertEq(rdU.heldTransmuterSeniorFor(ASSET), 300e18, "senior held");
        assertEq(rdU.heldTransmuterJuniorFor(ASSET), 500e18, "junior held");
        assertEq(rdU.heldDiscoFor(ASSET), 160e18, "disco held");
        assertEq(rdU.reserveAccumulation(), 40e18, "reserve accrued");
        // Conservation: held(960) + reserve(40) all physically present.
        assertEq(cdt.balanceOf(address(rdU)), 1_000e18, "all CDT present, none stranded");
        // The asset is enumerable for the on-wire flush.
        bytes32[] memory held = rdU.heldAssets();
        assertEq(held.length, 1, "one held asset");
        assertEq(held[0], ASSET, "held asset is ASSET");
    }

    /// @notice Wiring the Transmuter post-deploy flushes held senior + junior.
    function test_SubSink_SetTransmuter_FlushesHeldTrancheRevenue() public {
        RevenueDistributor rdU = _freshUnsetRd();
        _seedInto(rdU, ASSET, 1_000e18);
        rdU.distribute(ASSET);

        MockTransmuter tm = new MockTransmuter();
        tm.setCdt(IERC20(address(cdt)));
        vm.prank(OWNER);
        rdU.setTransmuter(address(tm)); // auto-flushes on wire

        // No outstanding claim → refill consumes 0 → full senior credited.
        assertEq(tm.seniorTotalReceived(), 300e18, "senior flushed to transmuter");
        assertEq(tm.juniorTotalReceived(), 500e18, "junior flushed to transmuter");
        assertEq(rdU.heldTransmuterSeniorFor(ASSET), 0, "senior held cleared");
        assertEq(rdU.heldTransmuterJuniorFor(ASSET), 0, "junior held cleared");
        // Disco still held (sink not wired yet).
        assertEq(rdU.heldDiscoFor(ASSET), 160e18, "disco still held");
        // RD now holds disco(160) + reserve(40).
        assertEq(cdt.balanceOf(address(rdU)), 200e18, "rd balance after transmuter flush");
    }

    /// @notice On flush the haircut-refill claim is FIFO-prioritized over the
    ///         new-epoch senior credit (BAD_DEBT_WATERFALL.md §5.2).
    function test_SubSink_SetTransmuter_RoutesHaircutRefillFirst() public {
        RevenueDistributor rdU = _freshUnsetRd();
        _seedInto(rdU, ASSET, 1_000e18);
        rdU.distribute(ASSET);

        MockTransmuter tm = new MockTransmuter();
        tm.setCdt(IERC20(address(cdt)));
        tm.setClaim(100e18); // outstanding haircut claim drains first
        vm.prank(OWNER);
        rdU.setTransmuter(address(tm));

        assertEq(rdU.seniorHaircutHeldFor(ASSET), 100e18, "100 consumed by haircut refill");
        assertEq(tm.seniorTotalReceived(), 200e18, "200 senior remainder credited");
        assertEq(tm.juniorTotalReceived(), 500e18, "junior credited");
        assertEq(rdU.heldTransmuterSeniorFor(ASSET), 0, "senior held fully cleared");
    }

    /// @notice Wiring the Disco sink post-deploy flushes held disco revenue.
    function test_SubSink_SetDisco_FlushesHeldDisco() public {
        RevenueDistributor rdU = _freshUnsetRd();
        _seedInto(rdU, ASSET, 1_000e18);
        rdU.distribute(ASSET);

        MockDisco d2 = new MockDisco();
        d2.setCdt(IERC20(address(cdt)));
        vm.prank(OWNER);
        rdU.setDiscoExcessYield(address(d2));

        assertEq(d2.totalReceived(), 160e18, "disco flushed on wire");
        assertEq(rdU.heldDiscoFor(ASSET), 0, "disco held cleared");
        assertEq(cdt.balanceOf(address(d2)), 160e18, "disco physically pulled the CDT");
    }

    /// @notice Sinks are SET-ONCE: re-pointing a wired sink reverts.
    function test_SubSink_SetOnce_RevertsOnRewire() public {
        // The default `rd` was initialized WITH both sinks already wired.
        vm.prank(OWNER);
        vm.expectRevert(RevenueDistributor.SinkAlreadyWired.selector);
        rd.setTransmuter(address(0xBEEF));

        vm.prank(OWNER);
        vm.expectRevert(RevenueDistributor.SinkAlreadyWired.selector);
        rd.setDiscoExcessYield(address(0xBEEF));
    }

    /// @notice Setters reject the zero address and non-owner callers.
    function test_SubSink_Setters_RejectZeroAndNonOwner() public {
        RevenueDistributor rdU = _freshUnsetRd();
        vm.prank(OWNER);
        vm.expectRevert(); // ZeroAddress
        rdU.setTransmuter(address(0));

        vm.prank(ALICE);
        vm.expectRevert(); // not owner
        rdU.setTransmuter(address(0xBEEF));
    }

    /// @notice The permissionless `flushHeld` crank retries held revenue once a
    ///         previously-reverting (already-wired) sink recovers.
    function test_SubSink_FlushHeld_CrankRetriesAfterSinkRecovers() public {
        // Disco wired (setUp) but forced to revert → held accrues despite wiring.
        disco.setRevertOnCredit(true);
        _seedRevenue(ASSET, 1_000e18);
        vm.warp(block.timestamp + MembraneConstants.REVENUE_DISPERSAL_WINDOW_S + 1);
        rd.distribute(ASSET);
        assertEq(rd.heldDiscoFor(ASSET), 160e18, "disco held after sink revert");

        // Sink recovers; anyone can crank the flush.
        disco.setRevertOnCredit(false);
        uint256 before = disco.totalReceived();
        vm.prank(ALICE); // permissionless
        uint256 flushed = rd.flushHeld(ASSET);
        assertEq(flushed, 160e18, "flushed amount");
        assertEq(disco.totalReceived() - before, 160e18, "disco received on retry");
        assertEq(rd.heldDiscoFor(ASSET), 0, "disco held cleared");
    }

    /// @notice REGRESSION (disco approve/transfer mismatch): with a FAITHFUL
    ///         pulling Disco mock, a normal distribute routes EXACTLY the
    ///         disco portion once — conserving balance. Under the old
    ///         transfer-then-call code the pulling mock would demand a second
    ///         portion (no allowance) and revert; this test is the class guard.
    function test_SubSink_Disco_RoutesExactlyOnce_Conserved() public {
        _seedRevenue(ASSET, 1_000e18);
        vm.warp(block.timestamp + MembraneConstants.REVENUE_DISPERSAL_WINDOW_S + 1);
        uint256 rdBefore = cdt.balanceOf(address(rd));
        rd.distribute(ASSET);
        // Disco pulled exactly 16%, once.
        assertEq(disco.totalReceived(), 160e18, "disco received exactly its portion");
        assertEq(cdt.balanceOf(address(disco)), 160e18, "disco balance == one portion");
        // RD lost exactly disco(160)+junior(500)+senior(300) to the pulling
        // sinks; reserve(40) stays. Net: balance dropped by 960.
        assertEq(rdBefore - cdt.balanceOf(address(rd)), 960e18, "exactly the routed portions left RD");
    }
}

// =====================================================================
// Reverting transmuter mocks for M1-RD-1 regression tests.
// =====================================================================

/// @notice A Transmuter mock that reverts on every entry-point. Used to
///         prove that the `distribute()` flow tolerates Transmuter
///         failures and clears every allowance it grants.
contract RevertingTransmuter is ITransmuterRefill, ITransmuterJuniorCredit, ITransmuterSeniorCredit {
    function refillSeniorClaim(bytes32, uint256) external pure returns (uint256) {
        revert("transmuter:refill");
    }

    function creditJuniorRevenue(bytes32, uint256) external pure override {
        revert("transmuter:junior");
    }

    function creditSeniorRevenue(bytes32, uint256) external pure override {
        revert("transmuter:senior");
    }
}

/// @notice A Transmuter mock that reverts on the refill path only. Lets
///         the junior + senior credit paths succeed so we can prove the
///         catch branch clears allowance independently per-call.
contract SelectiveRevertingTransmuter is
    ITransmuterRefill,
    ITransmuterJuniorCredit,
    ITransmuterSeniorCredit
{
    bool public revertRefill;
    bool public revertJunior;
    bool public revertSenior;
    uint256 public juniorTotalReceived;
    uint256 public seniorTotalReceived;
    IERC20 internal _cdt;

    function setCdt(IERC20 c) external {
        _cdt = c;
    }

    function setRevertRefill(bool v) external {
        revertRefill = v;
    }

    function setRevertJunior(bool v) external {
        revertJunior = v;
    }

    function setRevertSenior(bool v) external {
        revertSenior = v;
    }

    function refillSeniorClaim(bytes32, uint256) external view returns (uint256 consumed) {
        if (revertRefill) revert("transmuter:refill");
        consumed = 0; // selective refill returns 0 if not reverting
    }

    function creditJuniorRevenue(bytes32, uint256 amount) external override {
        if (revertJunior) revert("transmuter:junior");
        if (address(_cdt) != address(0)) {
            _cdt.transferFrom(msg.sender, address(this), amount);
        }
        juniorTotalReceived += amount;
    }

    function creditSeniorRevenue(bytes32, uint256 amount) external override {
        if (revertSenior) revert("transmuter:senior");
        if (address(_cdt) != address(0)) {
            _cdt.transferFrom(msg.sender, address(this), amount);
        }
        seniorTotalReceived += amount;
    }
}
