// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {CuratorRegistry, IFactoryView, IRevDistRevenueRouter} from "../../contracts/CuratorRegistry.sol";
import {CuratorRateIndex} from "../../contracts/CuratorRateIndex.sol";
import {CuratorRegistryRateFacet} from "../../contracts/CuratorRegistryRateFacet.sol";
import {ICuratorCarryLedger} from "../../contracts/interfaces/ICuratorCarryLedger.sol";
import {CuratorRegistryInvariants as Inv} from "../../contracts/invariants/CuratorRegistryInvariants.sol";
import {MembraneToken} from "../../contracts/lib/Tokenfactory.sol";

// =====================================================================
// Mocks (mirror test/CuratorRegistry.t.sol)
// =====================================================================

/// @notice Stand-in DeploymentVaultFactory recognition getter.
contract MockFactory is IFactoryView {
    mapping(address => bool) public recognized;
    mapping(address => bool) public isCuratorVault;
    mapping(address => address) public carryLedgerOf;

    function setVault(address v, bool ok) external {
        recognized[v] = ok;
    }

    function setPrimaryCuratorVault(address v, address ledger) external {
        isCuratorVault[v] = true;
        carryLedgerOf[v] = ledger;
    }

    function isFactoryVault(address v) external view returns (bool) {
        return recognized[v];
    }
}

/// @notice Bounded carry-ledger model for the Registry invariant handler. It
///         preserves independent exposure history and funded observations, so
///         the properties do not derive their expected result from RateIndex.
contract RegistryRateLedgerMock {
    struct ExposurePoint {
        uint64 timestamp;
        uint256 live;
        uint256 cumulative;
    }

    address public immutable vault;
    address public immutable registry;
    uint8 public constant assetDecimals = 18;

    uint256 public liveExposure;
    uint64 public graceStartedAt;
    uint64 public graceEndsAt;
    uint64 public lastObservationAt;
    bool public misreportLive;

    ExposurePoint[] private _exposurePoints;
    ICuratorCarryLedger.RawObservationLot[] private _lots;

    error OnlyRegistry(address caller);
    error ExposureMismatch(uint256 expected, uint256 actual);
    error InvalidObservationRange(uint256 cursor, uint256 upperExclusive, uint256 count);

    constructor(address vault_, address registry_) {
        vault = vault_;
        registry = registry_;
    }

    function setMisreportLive(bool value) external {
        misreportLive = value;
    }

    function recordExposureCheckpoint(uint256 beforeExposure, uint256 afterExposure) external {
        if (msg.sender != registry) revert OnlyRegistry(msg.sender);
        if (beforeExposure != liveExposure) revert ExposureMismatch(liveExposure, beforeExposure);
        uint64 now64 = uint64(block.timestamp);
        uint256 cumulative = cumulativeExposureAt(now64);
        liveExposure = afterExposure;
        _exposurePoints.push(ExposurePoint({timestamp: now64, live: afterExposure, cumulative: cumulative}));
        if (graceStartedAt == 0 && afterExposure != 0) {
            graceStartedAt = now64;
            graceEndsAt = now64 + uint64(7 days);
            lastObservationAt = now64;
        }
    }

    function appendObservation(uint256 amountNative) external {
        uint64 now64 = uint64(block.timestamp);
        uint64 from = lastObservationAt;
        if (amountNative == 0 || liveExposure == 0 || from == 0 || now64 <= from) return;
        uint64 id = uint64(_lots.length);
        _lots.push(
            ICuratorCarryLedger.RawObservationLot({
                venue: address(this),
                observationFrom: from,
                batchEntryIndex: 0,
                observationTo: now64,
                withdrawalBatchId: id,
                amountNative: amountNative,
                receiptHash: keccak256(abi.encode(vault, id, from, now64, amountNative))
            })
        );
        lastObservationAt = now64;
    }

    function maturityStateAt(uint64 timestamp)
        external
        view
        returns (uint256 live, uint256 mature, uint256 maturing, uint256 avoidanceEligible)
    {
        live = misreportLive ? liveExposure + 1 : liveExposure;
        if (graceStartedAt == 0 || timestamp < graceEndsAt) {
            maturing = live;
        } else {
            mature = live;
            avoidanceEligible = live;
        }
    }

    function cumulativeExposureAt(uint64 timestamp) public view returns (uint256 cumulative) {
        uint256 length = _exposurePoints.length;
        while (length != 0) {
            ExposurePoint memory point = _exposurePoints[--length];
            if (point.timestamp <= timestamp) {
                return point.cumulative + point.live * (timestamp - point.timestamp);
            }
        }
    }

    function rawObservationLotCount() external view returns (uint256) {
        return _lots.length;
    }

    /// @notice First append-monotone lot whose receipt can overlap a window
    ///         beginning at `timestamp` (`observationTo > timestamp`).
    function firstRawObservationAfter(uint64 timestamp) external view returns (uint256) {
        uint256 low;
        uint256 high = _lots.length;
        while (low < high) {
            uint256 mid = (low + high) >> 1;
            if (_lots[mid].observationTo <= timestamp) low = mid + 1;
            else high = mid;
        }
        return low;
    }

    function rawObservationLotAt(uint256 index) external view returns (ICuratorCarryLedger.RawObservationLot memory) {
        return _lots[index];
    }

    function rawObservationLots(uint256 cursor, uint256 upperExclusive, uint256 limit)
        external
        view
        returns (ICuratorCarryLedger.RawObservationLot[] memory lots, uint256 nextCursor)
    {
        uint256 count = _lots.length;
        if (upperExclusive > count || cursor > upperExclusive) {
            revert InvalidObservationRange(cursor, upperExclusive, count);
        }
        uint256 end = cursor + limit;
        if (end > upperExclusive) end = upperExclusive;
        lots = new ICuratorCarryLedger.RawObservationLot[](end - cursor);
        for (uint256 i; i < lots.length; ++i) {
            lots[i] = _lots[cursor + i];
        }
        nextCursor = end;
    }
}

/// @notice Stand-in RevenueDistributor slash sink.
contract MockRevDist is IRevDistRevenueRouter {
    uint256 public totalRecorded;

    function recordRevenue(bytes32, uint256 amount) external {
        totalRecorded += amount;
    }
}

/// @title CuratorRegistryHandler
/// @notice Foundry handler exercising the CuratorRegistry money + ranking paths
///         with bounded fuzzing. Vaults are a fixed 3-address set (all
///         factory-recognized) so the state space stays bounded and the
///         invariants can iterate a known membership. Each action pranks the
///         correct authority (the vault for its own writes; the ALLOCATOR organ
///         for the AUM ledger; this handler as the Transmuter exposure
///         publisher) and try/catches so a guard revert (not-listed, gate,
///         delay) is a no-op rather than a handler failure.
contract CuratorRegistryHandler is Test {
    CuratorRegistry internal immutable reg;
    MembraneToken internal immutable cdt;
    /// @notice The `CuratorAllocator` organ — the ONLY address the registry
    ///         accepts on `creditAum`/`debitAum` (T3/R15). Stubbed as an EOA:
    ///         the registry's write policy is `msg.sender == curatorAllocator`
    ///         and nothing more, so an EOA exercises all of it while keeping the
    ///         fuzzed state space to the registry's own storage.
    address internal immutable allocator;

    address[3] public vaults;
    RegistryRateLedgerMock[3] internal ledgers;

    uint256 public rankPurchaseViolations;
    uint256 public exposureRollbackAttempts;
    uint256 public exposureRollbackViolations;
    uint256 public exposurePublicationSuccesses;
    uint256 public observedPublicationSuccesses;

    /// @notice Last independently reconstructed membership facts at a
    ///         successful exposure/rate checkpoint. Time may advance without
    ///         changing these ghosts because RateIndex settlement is lazy.
    uint256[3] public settledLiveExposure;
    uint256[3] public settledIndexedAum;
    uint256[3] public settledBand;
    bool[3] public settledPresent;

    uint256[] private _touchedBands;
    mapping(uint256 => bool) private _bandTouched;

    constructor(
        CuratorRegistry reg_,
        MembraneToken cdt_,
        address allocator_,
        address[3] memory vaults_,
        address[3] memory ledgers_
    ) {
        reg = reg_;
        cdt = cdt_;
        allocator = allocator_;
        vaults = vaults_;
        for (uint256 i; i < 3; ++i) {
            ledgers[i] = RegistryRateLedgerMock(ledgers_[i]);
        }
        _touchBand(0);
    }

    function _vault(uint256 seed) internal view returns (address) {
        return vaults[seed % 3];
    }

    function _ledger(uint256 seed) internal view returns (RegistryRateLedgerMock) {
        return ledgers[seed % 3];
    }

    function touchedBandCount() external view returns (uint256) {
        return _touchedBands.length;
    }

    function touchedBandAt(uint256 index) external view returns (uint256) {
        return _touchedBands[index];
    }

    function _touchBand(uint256 band) internal {
        if (_bandTouched[band]) return;
        _bandTouched[band] = true;
        _touchedBands.push(band);
    }

    function _captureSettled(uint256 slot) internal {
        address v = vaults[slot];
        RegistryRateLedgerMock ledger = ledgers[slot];
        CuratorRateIndex index = CuratorRateIndex(reg.rateIndex());
        _touchBand(settledBand[slot]);

        uint256 live = ledger.liveExposure();
        (,,, uint256 eligible) = ledger.maturityStateAt(uint64(block.timestamp));
        uint256 indexedAum = eligible >= index.MIN_INDEXED_AUM() ? eligible : 0;
        uint256 band = live == 0 ? 0 : index.bandForRate(reg.ordinaryRate(v));

        settledLiveExposure[slot] = live;
        settledIndexedAum[slot] = indexedAum;
        settledBand[slot] = band;
        settledPresent[slot] = live != 0;
        _touchBand(band);
    }

    function _rankAuthorityHash(address vault) internal view returns (bytes32) {
        return keccak256(abi.encode(reg.ordinaryRate(vault), _indexStateHash(vault)));
    }

    function _checkRankNeutral(address vault, bytes32 beforeHash) internal {
        if (_rankAuthorityHash(vault) != beforeHash) ++rankPurchaseViolations;
    }

    function list(uint256 seed) external {
        try reg.list(_vault(seed)) {} catch {}
    }

    function postBond(uint256 seed, uint256 amount) external {
        amount = bound(amount, 1, 1_000_000e18);
        // The handler holds CDT and has approved the registry (setUp).
        try reg.postBond(_vault(seed), amount) {} catch {}
    }

    function beginUnbond(uint256 seed, uint256 newCap) external {
        address v = _vault(seed);
        newCap = bound(newCap, 0, 500_000e18);
        vm.prank(v);
        try reg.beginUnbond(v, newCap) {} catch {}
    }

    function completeUnbond(uint256 seed) external {
        address v = _vault(seed);
        vm.prank(v);
        try reg.completeUnbond(v) {} catch {}
    }

    function settlePayment(uint256 seed, uint256 amount) external {
        address v = _vault(seed);
        // Only listed vaults can settle; unlisted callers revert (no-op here).
        if (!reg.isListed(v)) return;
        uint256 bal = cdt.balanceOf(address(this));
        if (bal == 0) return;
        amount = bound(amount, 1, bal < 100_000e18 ? bal : 100_000e18);
        // Fund the vault from the handler stash and approve so the registry can
        // PULL the CDT (the new atomic settlePayment shape).
        cdt.transfer(v, amount);
        vm.prank(v);
        cdt.approve(address(reg), amount);
        bytes32 rankBefore = _rankAuthorityHash(v);
        vm.prank(v);
        try reg.settlePayment(amount) {
            _checkRankNeutral(v, rankBefore);
        } catch {}
    }

    function recordPrimaryPayment(uint256 seed, uint256 amount) external {
        address v = _vault(seed);
        if (!reg.isListed(v)) return;
        uint256 bal = cdt.balanceOf(address(this));
        if (bal == 0) return;
        amount = bound(amount, 1, bal < 100_000e18 ? bal : 100_000e18);
        cdt.transfer(v, amount);
        vm.prank(v);
        cdt.transfer(reg.revenueDistributor(), amount);
        bytes32 rankBefore = _rankAuthorityHash(v);
        vm.prank(v);
        try reg.recordPayment(v, amount) {
            _checkRankNeutral(v, rankBefore);
        } catch {}
    }

    function declareRate(uint256 seed, uint256 rateWad) external {
        address v = _vault(seed);
        rateWad = bound(rateWad, 0, 1e18);
        bytes32 rankBefore = _rankAuthorityHash(v);
        vm.prank(v);
        try reg.declareRate(v, rateWad) {
            _checkRankNeutral(v, rankBefore);
        } catch {}
    }

    function applyPendingRate(uint256 seed) external {
        address v = _vault(seed);
        bytes32 rankBefore = _rankAuthorityHash(v);
        try reg.applyPendingRate(v) {
            _checkRankNeutral(v, rankBefore);
        } catch {}
    }

    function syncExposure(uint256 seed, uint256 nextExposure) external {
        uint256 slot = seed % 3;
        address v = vaults[slot];
        if (!reg.isListed(v)) return;
        nextExposure = bound(nextExposure, 0, 1_000_000e18);
        try reg.syncRedemptionExposure(v, nextExposure) {
            _captureSettled(slot);
            ++exposurePublicationSuccesses;
        } catch {}
    }

    /// @notice Transmuter-authorized lazy settlement of unchanged live exposure.
    ///         Unlike `warp`, this action refreshes maturity/band membership.
    function checkpointMembership(uint256 seed) external {
        uint256 slot = seed % 3;
        address v = vaults[slot];
        if (!reg.isListed(v)) return;
        try reg.syncRedemptionExposure(v, ledgers[slot].liveExposure()) {
            _captureSettled(slot);
        } catch {}
    }

    function recordObservedYield(uint256 seed, uint256 amountNative) external {
        RegistryRateLedgerMock ledger = _ledger(seed);
        if (!reg.isListed(_vault(seed)) || ledger.liveExposure() == 0) return;
        amountNative = bound(amountNative, 1, 100_000e18);
        ledger.appendObservation(amountNative);
    }

    function refreshObservedRate(uint256 seed) external {
        uint256 slot = seed % 3;
        address v = vaults[slot];
        if (!reg.isListed(v) || reg.redemptionExposure(v) == 0) return;
        bool finalized;
        try reg.beginRateRefresh(v) returns (bool done) {
            finalized = done;
        } catch {
            return;
        }
        for (uint256 i; !finalized && i < 4; ++i) {
            try reg.continueRateRefresh(v, 32) returns (bool done, uint256) {
                finalized = done;
            } catch {
                return;
            }
        }
        if (finalized) {
            _captureSettled(slot);
            if (reg.rawVenueRate(v) != 0) ++observedPublicationSuccesses;
        }
    }

    /// @notice Force the ledger's post-write live-state validation to fail and
    ///         assert that Registry exposure, RateIndex membership, and ledger
    ///         exposure all roll back together.
    function syncExposureRollbackProbe(uint256 seed, uint256 nextExposure) external returns (bytes memory revertData) {
        address v = _vault(seed);
        RegistryRateLedgerMock ledger = _ledger(seed);
        if (!reg.isListed(v)) return revertData;
        nextExposure = bound(nextExposure, 0, 1_000_000e18);
        uint256 exposureBefore = reg.redemptionExposure(v);
        uint256 ledgerBefore = ledger.liveExposure();
        bytes32 indexBefore = _indexStateHash(v);
        ++exposureRollbackAttempts;
        ledger.setMisreportLive(true);
        bool succeeded;
        try reg.syncRedemptionExposure(v, nextExposure) {
            succeeded = true;
        } catch (bytes memory reason) {
            revertData = reason;
        }
        ledger.setMisreportLive(false);
        if (
            succeeded || reg.redemptionExposure(v) != exposureBefore || ledger.liveExposure() != ledgerBefore
                || _indexStateHash(v) != indexBefore
        ) ++exposureRollbackViolations;
    }

    function _indexStateHash(address vault) internal view returns (bytes32) {
        (uint256 live, uint256 indexedAum, uint256 band, bool present, uint256 memberIndexPlusOne) =
            CuratorRateIndex(reg.rateIndex()).vaultState(vault);
        return keccak256(abi.encode(live, indexedAum, band, present, memberIndexPlusOne));
    }

    // ------------------------------------------------------------------
    // Tracked-AUM flows (T3/R15). The predecessor `setAum(seed, aum)` fuzzed a
    // LEVEL; there is no level-setter any more, by design. The predecessor to
    // THAT — a vault-pranked `creditAum(amount)` — is gone too: the ledger is
    // organ-written, so the authority here is the allocator and the vault is
    // named in the argument.
    //
    // The `peakAum`/`peakDay` ghost state that used to live here was DELETED
    // with the 30-day AUM high-water it shadowed. There is no window floor left
    // to check a peak against, and a ghost that outlived its invariant is worse
    // than no ghost: it silently keeps passing.
    // ------------------------------------------------------------------

    function creditAum(uint256 seed, uint256 amount) external {
        address v = _vault(seed);
        amount = bound(amount, 0, 1_000_000_000e18);
        vm.prank(allocator);
        try reg.creditAum(v, amount) {} catch {}
    }

    function debitAum(uint256 seed, uint256 amount) external {
        address v = _vault(seed);
        amount = bound(amount, 0, 1_000_000_000e18);
        vm.prank(allocator);
        try reg.debitAum(v, amount) {} catch {}
    }

    // ------------------------------------------------------------------
    // ORGAN-EXCLUSIVITY probe (T3/R15). This is the entrypoint the
    // `invariant_only_allocator_can_move_tracked_aum` detector is built on: it
    // hammers the ledger from addresses that are NOT the allocator — including
    // the vault itself, the curator's classic self-report caller, and the owner
    // — and records whether any of them ever landed.
    //
    // GHOST STATE. `unauthorizedLedgerWrites` counts a probe as a WRITE if the
    // call did not revert OR if `trackedAum` moved across it. Both signals are
    // kept because they fail differently: a future `creditAum` that swallows a
    // bad caller and returns quietly trips the first, and one that reverts
    // AFTER a partial write (or writes through some other path the probe
    // happens to touch) trips the second. `unauthorizedAttempts` exists so a
    // reviewer can confirm the probe actually ran rather than reading a zero
    // that means "never fired".
    // ------------------------------------------------------------------

    uint256 public unauthorizedLedgerWrites;
    uint256 public unauthorizedAttempts;

    /// @dev A caller that is deliberately NOT the allocator. The vault itself is
    ///      the first candidate on purpose — it is the exact caller the old
    ///      design authorized, so it is the regression that matters most.
    function _nonAllocator(uint256 seed, address vault_) internal view returns (address who) {
        uint256 pick = seed % 4;
        if (pick == 0) who = vault_;
        else if (pick == 1) who = address(this);
        else if (pick == 2) who = reg.owner();
        else who = address(uint160(uint256(keccak256(abi.encode(seed)))));
        // Never accidentally fuzz INTO the authorized organ — that would make a
        // legitimate success look like a violation.
        if (who == allocator || who == address(0)) who = vault_;
    }

    function creditAumUnauthorized(uint256 seed, uint256 callerSeed, uint256 amount) external {
        address v = _vault(seed);
        address who = _nonAllocator(callerSeed, v);
        amount = bound(amount, 1, 1_000_000_000e18);

        uint256 before = reg.trackedAum(v);
        unauthorizedAttempts++;
        vm.prank(who);
        try reg.creditAum(v, amount) {
            unauthorizedLedgerWrites++;
        } catch {}
        if (reg.trackedAum(v) != before) unauthorizedLedgerWrites++;
    }

    function debitAumUnauthorized(uint256 seed, uint256 callerSeed, uint256 amount) external {
        address v = _vault(seed);
        address who = _nonAllocator(callerSeed, v);
        amount = bound(amount, 1, 1_000_000_000e18);

        uint256 before = reg.trackedAum(v);
        unauthorizedAttempts++;
        vm.prank(who);
        try reg.debitAum(v, amount) {
            unauthorizedLedgerWrites++;
        } catch {}
        if (reg.trackedAum(v) != before) unauthorizedLedgerWrites++;
    }

    function warp(uint256 jumpSeconds) external {
        jumpSeconds = bound(jumpSeconds, 1, 30 days);
        vm.warp(block.timestamp + jumpSeconds);
    }
}

/// @title CuratorRegistryInvariantsTest
/// @notice Invariant suite for the curator registry (PORT-ONLY, HP-7/8/25/37c):
///         bond conservation, ramp/curve/cap bounds, and ordinary
///         observed-funded RateIndex consistency. Mirrors the house pattern in
///         test/invariants/DebtInvariants.t.sol.
contract CuratorRegistryInvariantsTest is Test {
    CuratorRegistry internal reg;
    MembraneToken internal cdt;
    MockFactory internal factory;
    MockRevDist internal revdist;
    CuratorRegistryHandler internal handler;

    address internal constant OWNER = address(0xA11CE);
    address internal constant GOV = address(0xB0B);
    address internal constant ENGINE = address(0xE491E);

    address internal constant V1 = address(0xA011);
    address internal constant V2 = address(0xA022);
    address internal constant V3 = address(0xA033);

    /// @dev The `CuratorAllocator` organ (EOA stub — see the handler note).
    address internal constant ALLOCATOR = address(0xA110C);

    function setUp() public {
        cdt = new MembraneToken("CDT", "CDT", OWNER);
        reg = new CuratorRegistry(OWNER, GOV, IERC20(address(cdt)));
        factory = new MockFactory();
        revdist = new MockRevDist();

        factory.setVault(V1, true);
        factory.setVault(V2, true);
        factory.setVault(V3, true);

        vm.prank(OWNER);
        reg.initialize(address(revdist), address(factory), ENGINE, ALLOCATOR);

        address[3] memory vs = [V1, V2, V3];
        address[3] memory ledgerAddresses;
        for (uint256 i; i < 3; ++i) {
            RegistryRateLedgerMock ledger = new RegistryRateLedgerMock(vs[i], address(reg));
            ledgerAddresses[i] = address(ledger);
            factory.setPrimaryCuratorVault(vs[i], address(ledger));
        }
        handler = new CuratorRegistryHandler(reg, cdt, ALLOCATOR, vs, ledgerAddresses);

        vm.prank(OWNER);
        reg.setTransmuter(address(handler));

        // Fund the handler with CDT and approve the registry so postBond can
        // pull real custody (the bond-conservation invariant is only meaningful
        // once actual CDT is escrowed).
        vm.startPrank(OWNER);
        cdt.grantRole(cdt.MINTER_ROLE(), OWNER);
        cdt.mint(address(handler), 100_000_000e18);
        vm.stopPrank();
        vm.prank(address(handler));
        cdt.approve(address(reg), type(uint256).max);

        targetContract(address(handler));
    }

    function _vaults() internal view returns (address[3] memory vs) {
        vs = [V1, V2, V3];
    }

    // ----------------------------------------------------------------
    // Invariants
    // ----------------------------------------------------------------

    /// @notice Bond conservation: the CDT the registry physically holds always
    ///         covers the sum of live bonds (donations may push strictly above).
    function invariant_bond_conservation() public view {
        assertTrue(Inv.inv_bond_conservation(cdt.balanceOf(address(reg)), reg.totalBonded()));
    }

    /// @notice Two-role access control stays distinct.
    function invariant_owner_governance_distinct() public view {
        assertTrue(Inv.inv_owner_governance_distinct(reg.owner(), reg.governance()));
    }

    /// @notice rampOf ∈ [0, 1e18] for every vault.
    function invariant_ramp_bounded() public view {
        address[3] memory vs = _vaults();
        for (uint256 i = 0; i < 3; i++) {
            assertTrue(Inv.inv_ramp_bounded(reg.rampOf(vs[i])));
        }
    }

    /// @notice bondCurveWad(ramp) ∈ [FLOOR, START] for every vault.
    function invariant_bond_curve_bounded() public view {
        address[3] memory vs = _vaults();
        for (uint256 i = 0; i < 3; i++) {
            uint256 curve = reg.bondCurveWad(reg.rampOf(vs[i]));
            assertTrue(Inv.inv_bond_curve_bounded(curve, reg.BOND_CURVE_FLOOR_WAD(), reg.BOND_CURVE_START_WAD()));
        }
    }

    /// @notice aumCap >= BASE_CAP for every LISTED vault (unlisted returns 0).
    function invariant_cap_monotone_for_listed() public view {
        address[3] memory vs = _vaults();
        for (uint256 i = 0; i < 3; i++) {
            if (reg.isListed(vs[i])) {
                assertTrue(Inv.inv_cap_monotone(reg.aumCap(vs[i]), reg.BASE_CAP()));
            }
        }
    }

    /// @notice Positive live Transmuter exposure is present exactly once in the
    ///         last checkpoint-settled 0.1%-point ordinary observed-funded band.
    ///         The carry ledger, Registry cache, and RateIndex live amount agree;
    ///         time-only warps do not manufacture a new settled expectation.
    function invariant_live_exposure_membership_and_quantization() public view {
        address[3] memory vs = _vaults();
        CuratorRateIndex index = CuratorRateIndex(reg.rateIndex());
        for (uint256 i = 0; i < 3; i++) {
            address v = vs[i];
            (uint256 live, uint256 indexedAum, uint256 band, bool present, uint256 memberIndexPlusOne) =
                index.vaultState(v);
            uint256 ledgerLive = RegistryRateLedgerMock(factory.carryLedgerOf(v)).liveExposure();
            assertEq(reg.redemptionExposure(v), ledgerLive, "Registry exposure diverged from carry ledger");
            assertEq(live, ledgerLive, "RateIndex exposure diverged from carry ledger");
            assertEq(live, handler.settledLiveExposure(i), "live exposure changed outside settlement");
            assertEq(indexedAum, handler.settledIndexedAum(i), "settled avoidance weight drift");
            assertEq(band, handler.settledBand(i), "settled ordinary band drift");
            assertEq(present, handler.settledPresent(i), "settled membership presence drift");
            assertEq(reg.inRedemptionSet(v), present, "Registry membership wrapper drift");
            if (!present) {
                assertEq(memberIndexPlusOne, 0, "absent member retained an index");
                continue;
            }
            assertEq(reg.bucketOf(v), handler.settledBand(i), "Registry band wrapper drift");
            assertGt(memberIndexPlusOne, 0, "present member lost swap-pop index");
            (address member, uint256 memberLive) = index.bandMemberAt(band, memberIndexPlusOne - 1);
            assertEq(member, v, "swap-pop member index points at another vault");
            assertEq(memberLive, ledgerLive, "member exposure drift");
        }
    }

    /// @notice Every band ever occupied by the bounded handler exactly matches
    ///         the three settled ghosts. This catches abandoned swap-pop array
    ///         entries, live-AUM residue, and bitmap occupancy after moves/removals.
    ///         No ordering promise is imposed inside a band.
    function invariant_swap_pop_member_index_consistent() public view {
        address[3] memory vs = _vaults();
        CuratorRateIndex index = CuratorRateIndex(reg.rateIndex());
        uint256 touched = handler.touchedBandCount();
        for (uint256 t; t < touched; ++t) {
            uint256 band = handler.touchedBandAt(t);
            uint256 expectedCount;
            uint256 expectedLive;
            uint256 expectedNext = index.NO_LIVE_BAND();
            for (uint256 i; i < 3; ++i) {
                if (!handler.settledPresent(i)) continue;
                uint256 memberBand = handler.settledBand(i);
                if (memberBand == band) {
                    ++expectedCount;
                    expectedLive += handler.settledLiveExposure(i);
                }
                if (memberBand >= band && memberBand < expectedNext) expectedNext = memberBand;
            }

            assertEq(index.bandMemberCount(band), expectedCount, "abandoned band member count");
            (address[] memory members, uint256[] memory exposures, uint256 nextCursor) =
                index.bandMembers(band, 0, index.MAX_PAGE_SIZE());
            assertEq(members.length, expectedCount, "band member page length drift");
            assertEq(exposures.length, expectedCount, "band exposure page length drift");
            assertEq(nextCursor, expectedCount, "band page cursor drift");
            assertEq(index.liveBandAum(band), expectedLive, "abandoned live-band AUM");
            assertEq(index.nextLiveBand(band), expectedNext, "live-band bitmap occupancy drift");

            bool[3] memory seen;
            for (uint256 j; j < members.length; ++j) {
                uint256 slot = 3;
                for (uint256 i; i < 3; ++i) {
                    if (members[j] == vs[i]) slot = i;
                }
                assertLt(slot, 3, "band contains an unknown vault");
                assertFalse(seen[slot], "band contains duplicate vault");
                seen[slot] = true;
                assertTrue(handler.settledPresent(slot), "band contains absent vault");
                assertEq(handler.settledBand(slot), band, "vault retained in abandoned band");
                assertEq(exposures[j], handler.settledLiveExposure(slot), "band member exposure drift");
            }
            for (uint256 i; i < 3; ++i) {
                if (handler.settledPresent(i) && handler.settledBand(i) == band) {
                    assertTrue(seen[i], "settled member missing from band");
                }
            }
        }
    }

    /// @notice Live redemption sums and avoidance tree aggregates conserve the
    ///         independent per-vault exposure/eligibility facts exactly.
    function invariant_rate_index_aggregates_conserved() public view {
        CuratorRateIndex index = CuratorRateIndex(reg.rateIndex());
        uint256 expectedIndexed;
        uint256 expectedWeighted;
        uint256[3] memory indexedByVault;
        uint256[3] memory bandByVault;
        for (uint256 i; i < 3; ++i) {
            uint256 expectedVaultIndexed = handler.settledIndexedAum(i);
            uint256 band = handler.settledBand(i);
            expectedIndexed += expectedVaultIndexed;
            expectedWeighted += expectedVaultIndexed * band;
            indexedByVault[i] = expectedVaultIndexed;
            bandByVault[i] = band;
        }
        (uint256 aggregateIndexed, uint256 aggregateWeighted) = index.aggregateState();
        assertEq(aggregateIndexed, expectedIndexed, "selected AUM root drift");
        assertEq(aggregateWeighted, expectedWeighted, "weighted band root drift");

        (uint256 avoidance, uint256 selected) = index.avoidanceRate();
        uint256 expectedSelected = expectedIndexed * index.DISCOVERY_BPS() / index.BPS();
        assertEq(selected, expectedSelected, "cheapest-depth selected AUM drift");
        if (selected == 0) {
            assertEq(avoidance, 0);
        } else {
            for (uint256 i = 1; i < 3; ++i) {
                uint256 band = bandByVault[i];
                uint256 indexedAum = indexedByVault[i];
                uint256 j = i;
                while (j != 0 && bandByVault[j - 1] > band) {
                    bandByVault[j] = bandByVault[j - 1];
                    indexedByVault[j] = indexedByVault[j - 1];
                    --j;
                }
                bandByVault[j] = band;
                indexedByVault[j] = indexedAum;
            }
            uint256 remaining = selected;
            uint256 weighted;
            for (uint256 i; i < 3 && remaining != 0; ++i) {
                uint256 take = indexedByVault[i] < remaining ? indexedByVault[i] : remaining;
                weighted += bandByVault[i] * take;
                remaining -= take;
            }
            assertEq(remaining, 0, "selected depth exceeds indexed AUM");
            assertEq(avoidance, weighted * reg.BUCKET_WIDTH_WAD() / selected, "avoidance mean drift");
        }
    }

    /// @notice The bucket-walk upper bound never escapes the clamp (Bug08):
    ///         `_maxSeenBucket` growing past `MAX_BUCKET_INDEX` means some
    ///         path let a raw rate-derived index into `_bucketAdd`, which
    ///         re-opens the unbounded-walk DoS. Class detector for
    ///         "attacker-inflatable index bounds a storage walk".
    function invariant_bucket_walk_bounded() public view {
        assertLe(reg.highestSeenBucket(), reg.MAX_BUCKET_INDEX());
        address[3] memory vs = _vaults();
        for (uint256 i = 0; i < 3; i++) {
            assertLe(reg.bucketOf(vs[i]), reg.MAX_BUCKET_INDEX());
        }
    }

    /// @notice Declaration, pending activation, and either cumulative-payment
    ///         surface cannot buy ordinary observed rank without an authenticated
    ///         RateIndex publication.
    function invariant_declaration_and_payment_cannot_buy_rank() public view {
        assertEq(handler.rankPurchaseViolations(), 0, "declaration/payment moved observed rank");
    }

    /// @notice A post-checkpoint carry-ledger mismatch rolls exposure and
    ///         membership back atomically instead of publishing split authority.
    function invariant_exposure_publication_is_atomic() public view {
        assertEq(handler.exposureRollbackViolations(), 0, "failed exposure publication left partial state");
    }

    // ----------------------------------------------------------------
    // R15 CLASS DETECTOR (bug-to-hardening artifact 2 of 3; the historical
    // instance is test/regression/R15TrackedAum.t.sol; observed-exposure
    // instances are test/regression/R15ObservedExposure.t.sol).
    //
    // THE CLASS: "a rate denominator can be driven below the capital the
    // protocol actually observed entering." R15 was one instance of it — a
    // self-reported `setAum(totalAssets())` following a curator-chosen venue
    // mark toward zero. The four invariants below fail for ANY member of the
    // class, whatever the route: a new level-setter, an unguarded debit, a
    // restored zero-denominator clamp, or — the one the organ rework adds — a
    // second writer who can author the number without moving the capital.
    //
    // They run under plain `forge test` — Foundry picks up `invariant_*` on
    // this contract, and `targetContract(handler)` is already wired in setUp.
    // ----------------------------------------------------------------

    /// @notice THE requirement, stated directly: the rate denominator is never
    ///         below net tracked inflow. `trackedInflow - trackedOutflow` is
    ///         computed from the two independent monotone legs rather than read
    ///         from `trackedAum`, so a bug that desynchronizes the ledger from
    ///         its own flow history is caught here too.
    function invariant_rate_denominator_never_below_net_tracked_inflow() public view {
        address[3] memory vs = _vaults();
        for (uint256 i = 0; i < 3; i++) {
            uint256 net = reg.trackedInflow(vs[i]) - reg.trackedOutflow(vs[i]);
            assertGe(reg.rateDenominator(vs[i]), net, "R15 class: denominator driven below net observed inflow");
        }
    }

    /// @notice Ledger conservation: outflow can never exceed inflow, and the
    ///         two legs must reconcile to the live balance exactly. A clamped
    ///         debit must record only the amount it APPLIED, never the amount
    ///         requested — otherwise the identity drifts and the invariant
    ///         above starts checking against a number that means nothing.
    function invariant_tracked_ledger_conserved() public view {
        address[3] memory vs = _vaults();
        for (uint256 i = 0; i < 3; i++) {
            uint256 inflow = reg.trackedInflow(vs[i]);
            uint256 outflow = reg.trackedOutflow(vs[i]);
            assertGe(inflow, outflow, "R15 class: outflow exceeded inflow");
            assertEq(inflow - outflow, reg.trackedAum(vs[i]), "R15 class: ledger legs do not reconcile");
        }
    }

    /// @notice ORGAN EXCLUSIVITY: nothing but the wired `curatorAllocator` can
    ///         move tracked AUM. This replaces the deleted
    ///         `invariant_denominator_floored_by_live_window_peak`, and it
    ///         guards the same class from the other end.
    ///
    ///         The high-water floor existed because the ledger's writer could
    ///         not be trusted: a vault reporting its own flows could withdraw
    ///         its way to a ~0 denominator, so the denominator was floored
    ///         behind its back. With the writer replaced by an organ that must
    ///         actually move ERC-20 to write, the correct defense is no longer
    ///         "distrust the number" but "constrain who may author it" — so the
    ///         thing to hold invariant is the AUTHORSHIP, not a floor.
    ///
    ///         Falsified by any future change that re-admits a second writer:
    ///         a restored vault self-report, an owner override, a
    ///         `msg.sender`-keyed convenience path, or an auth check that
    ///         degrades to a no-op when `curatorAllocator` is unset.
    function invariant_only_allocator_can_move_tracked_aum() public view {
        assertEq(
            handler.unauthorizedLedgerWrites(), 0, "R15 class: a non-allocator caller reached the tracked-AUM ledger"
        );
    }

    /// @notice Divmod carry is canonical after every rate/AUM checkpoint.
    ///         A remainder outside the denominator would double-count whole
    ///         allowance units on the next segment.
    function invariant_apr_allowance_remainder_is_canonical() public view {
        address[3] memory vs = _vaults();
        uint256 denominator = 1e18 * 365 days;
        for (uint256 i = 0; i < 3; i++) {
            assertLt(reg.aprAllowanceRemainder(vs[i]), denominator);
            assertGe(reg.aprAllowance(vs[i]), reg.accruedAprAllowance(vs[i]));
            if (reg.accruedAprAllowance(vs[i]) == type(uint256).max) {
                assertEq(reg.aprAllowanceRemainder(vs[i]), 0);
            }
        }
    }

    // ----------------------------------------------------------------
    // Direct predicate branch tests (Foundry invariant runs don't register
    // source coverage; these do).
    // ----------------------------------------------------------------

    /// @dev Proves the organ-exclusivity PROBE actually fires, so
    ///      `invariant_only_allocator_can_move_tracked_aum` reading zero means
    ///      "every unauthorized attempt was rejected", not "the entrypoint was
    ///      never reached". Drives all four `_nonAllocator` branches — vault,
    ///      handler, owner, and a hashed stranger — against a listed vault with
    ///      a real balance, so a rejection cannot be confused with a no-op on
    ///      an empty ledger.
    function test_probe_unauthorized_aum_writes_are_all_rejected() public {
        handler.list(0); // list V1
        vm.prank(ALLOCATOR);
        reg.creditAum(V1, 1000e18);
        assertEq(reg.trackedAum(V1), 1000e18, "seeded via the organ");

        for (uint256 callerSeed = 0; callerSeed < 4; callerSeed++) {
            handler.creditAumUnauthorized(0, callerSeed, 500e18);
            handler.debitAumUnauthorized(0, callerSeed, 500e18);
        }

        assertEq(handler.unauthorizedAttempts(), 8, "probe did not fire on every branch");
        assertEq(handler.unauthorizedLedgerWrites(), 0, "a non-allocator caller reached the ledger");
        assertEq(reg.trackedAum(V1), 1000e18, "ledger unchanged by 8 unauthorized attempts");
    }

    function test_handler_publishes_live_exposure_and_observed_funded_membership() public {
        handler.list(0);
        handler.syncExposure(0, 100e18);
        assertEq(reg.redemptionExposure(V1), 100e18);
        assertEq(reg.bucketOf(V1), reg.GENESIS_AVOIDANCE_RATE_WAD() / reg.BUCKET_WIDTH_WAD());

        handler.declareRate(0, 10e16);
        uint256 bootstrapBand = reg.bucketOf(V1);
        handler.warp(7 days);
        handler.applyPendingRate(0);
        assertEq(reg.bucketOf(V1), bootstrapBand, "time/pending activation eagerly moved membership");
        handler.checkpointMembership(0);
        assertEq(reg.bucketOf(V1), 0, "expired bootstrap remained ranked");

        handler.recordObservedYield(0, 1e18);
        handler.refreshObservedRate(0);
        assertGt(reg.ordinaryRate(V1), 0, "funded observation did not publish");
        assertEq(reg.bucketOf(V1), reg.redemptionBucketOf(V1));
        assertTrue(reg.bucketOf(V1) != bootstrapBand || reg.ordinaryRate(V1) == reg.GENESIS_AVOIDANCE_RATE_WAD());
        assertEq(handler.observedPublicationSuccesses(), 1);

        uint256 bandBefore = reg.bucketOf(V1);
        handler.declareRate(0, 1e18);
        handler.warp(7 days);
        handler.applyPendingRate(0);
        handler.recordPrimaryPayment(0, 1e18);
        handler.settlePayment(0, 1e18);
        assertEq(reg.bucketOf(V1), bandBefore, "declaration/payment bought observed rank");
        assertEq(handler.rankPurchaseViolations(), 0);
    }

    function test_band_move_and_removal_leave_no_ghost_occupancy() public {
        handler.list(0);
        handler.syncExposure(0, 100e18);
        CuratorRateIndex index = CuratorRateIndex(reg.rateIndex());
        uint256 bootstrapBand = reg.bucketOf(V1);
        assertEq(index.bandMemberCount(bootstrapBand), 1);

        handler.warp(7 days);
        handler.checkpointMembership(0);
        assertEq(reg.bucketOf(V1), 0);
        assertEq(index.bandMemberCount(bootstrapBand), 0);
        assertEq(index.liveBandAum(bootstrapBand), 0);
        assertEq(index.bandMemberCount(0), 1);

        handler.syncExposure(0, 0);
        assertEq(index.bandMemberCount(0), 0);
        assertEq(index.liveBandAum(0), 0);
        assertEq(index.nextLiveBand(0), index.NO_LIVE_BAND());
    }

    function test_exposure_validation_failure_rolls_every_authority_back() public {
        handler.list(0);
        handler.syncExposure(0, 100e18);
        bytes memory revertData = handler.syncExposureRollbackProbe(0, 50e18);
        assertEq(
            revertData,
            abi.encodeWithSelector(CuratorRegistryRateFacet.ExposureCheckpointMismatch.selector, 50e18, 50e18 + 1)
        );
        assertEq(handler.exposureRollbackAttempts(), 1);
        assertEq(handler.exposureRollbackViolations(), 0);
        assertEq(reg.redemptionExposure(V1), 100e18);
    }

    function test_unbond_uses_exact_fourteen_day_delay() public {
        handler.list(1);
        handler.postBond(1, 100e18);
        uint256 baseCap = reg.BASE_CAP();
        vm.prank(V2);
        reg.beginUnbond(V2, baseCap);
        (bool active,, uint64 readyTime) = reg.pendingUnbond(V2);
        assertTrue(active);
        assertEq(readyTime, block.timestamp + 14 days);

        vm.warp(uint256(readyTime) - 1);
        vm.prank(V2);
        vm.expectRevert(abi.encodeWithSelector(CuratorRegistry.UnbondNotReady.selector, readyTime));
        reg.completeUnbond(V2);

        vm.warp(readyTime);
        vm.prank(V2);
        reg.completeUnbond(V2);
        (active,,) = reg.pendingUnbond(V2);
        assertFalse(active);
    }

    function test_predicate_bond_conservation_branches() public pure {
        assertTrue(Inv.inv_bond_conservation(100, 100));
        assertTrue(Inv.inv_bond_conservation(150, 100));
        assertFalse(Inv.inv_bond_conservation(90, 100));
    }

    function test_predicate_ramp_bounded_branches() public pure {
        assertTrue(Inv.inv_ramp_bounded(0));
        assertTrue(Inv.inv_ramp_bounded(1e18));
        assertFalse(Inv.inv_ramp_bounded(1e18 + 1));
    }

    function test_predicate_bond_curve_bounded_branches() public pure {
        assertTrue(Inv.inv_bond_curve_bounded(5e16, 5e16, 20e16));
        assertTrue(Inv.inv_bond_curve_bounded(20e16, 5e16, 20e16));
        assertFalse(Inv.inv_bond_curve_bounded(4e16, 5e16, 20e16));
        assertFalse(Inv.inv_bond_curve_bounded(21e16, 5e16, 20e16));
    }

    function test_predicate_cap_monotone_branches() public pure {
        assertTrue(Inv.inv_cap_monotone(100_000e18, 100_000e18));
        assertTrue(Inv.inv_cap_monotone(200_000e18, 100_000e18));
        assertFalse(Inv.inv_cap_monotone(99_999e18, 100_000e18));
    }

    function test_predicate_owner_governance_distinct_branches() public pure {
        assertTrue(Inv.inv_owner_governance_distinct(address(1), address(2)));
        assertFalse(Inv.inv_owner_governance_distinct(address(1), address(1)));
    }
}
