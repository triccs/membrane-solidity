// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {IERC4626} from "@openzeppelin/contracts/interfaces/IERC4626.sol";
import {DecimalNormalizer} from "../lib/DecimalNormalizer.sol";
import {ICuratorCarryLedger} from "../interfaces/ICuratorCarryLedger.sol";
import {CuratorIncentiveStorage as S} from "./CuratorIncentiveStorage.sol";

interface IRedemptionServedAssetFacet {
    function servedAsset() external view returns (address);
    function servedAssetDecimals() external view returns (uint8);
}

interface ICuratorRedemptionVaultState {
    function asset() external view returns (address);
    function cdt() external view returns (address);
    function registry() external view returns (address);
    function idleLedger() external view returns (uint256);
    function withdrawQueueLength() external view returns (uint256);
    function withdrawQueue(uint256 index) external view returns (address);
    function applyRedemptionState(
        address engine,
        address servedAsset,
        address settlementReceiver,
        uint256 gathered,
        uint256 served,
        uint256 cdtKeep
    ) external;
}

interface ICuratorRedemptionTrackedAum {
    function trackedAum(address vault) external view returns (uint256);
}

/// @notice Fixed delegate-only redemption execution facet. It shares the
///         CuratorVault incentive namespace and has no ordinary storage.
contract CuratorRedemptionFacet {
    using Math for uint256;

    uint256 private constant WAD = 1e18;
    // The supported ownerless DeploymentVault path measures below this outer
    // cap while composing its separately capped `total` and `liquid` reads.
    // This is a measured bound, not a promise that two arbitrary 40k children
    // can each consume their full stipend after wrapper/EIP-150 overhead.
    // Failure still degrades conservatively to zero rather than reverting.
    uint256 private constant EXT_VIEW_GAS = 80_000;
    uint256 private constant REDEMPTION_RETRY_DELAY = 12 hours;
    uint256 private constant REDEMPTION_VENUE_CALL_GAS = 200_000;
    uint256 private constant POST_REDEMPTION_TAIL_GAS = 180_000;
    uint256 private constant JOURNAL_BASE_GAS = 60_000;
    uint256 private constant JOURNAL_GAS_PER_FACT = 300_000;
    uint256 private constant CALL_AND_EIP150_MARGIN = 15_000;
    uint256 private constant FAILURE_AND_CURSOR_GAS = 50_000;
    address private immutable SELF = address(this);

    event CuratorLossQueued(uint256 loss, uint256 basis, uint256 total);
    event VenueRedemptionFailed(address indexed venue, uint64 retryAt);
    event VenueRedemptionRecovered(address indexed venue);

    error OnlyDelegateCall();
    error InvalidVenueShareBurn();

    struct DrainState {
        uint256 need;
        uint256 gathered;
        uint256 factCount;
        uint256 start;
        uint256 len;
    }

    modifier delegated() {
        if (address(this) == SELF) revert OnlyDelegateCall();
        _;
    }

    function measuredWithdraw(address venue, uint256 amount, address asset_, uint256 managedBasis, bool deferJournal)
        external
        delegated
        returns (uint256 got, uint256 beforeShares, uint256 burned)
    {
        IERC20 a = IERC20(asset_);
        uint256 pre = a.balanceOf(address(this));
        beforeShares = IERC4626(venue).balanceOf(address(this));
        IERC4626(venue).withdraw(amount, address(this), address(this));
        uint256 afterShares = IERC4626(venue).balanceOf(address(this));
        burned = beforeShares > afterShares ? beforeShares - afterShares : 0;
        got = a.balanceOf(address(this)) - pre;
        if (deferJournal) {
            if (burned == 0 && got != 0) revert InvalidVenueShareBurn();
        } else {
            _recordWithdrawal(venue, got, managedBasis, beforeShares, burned);
        }
    }

    function measuredRedeemWorthless(address venue, address asset_, uint256 managedBasis, bool deferJournal)
        external
        delegated
        returns (uint256 got, uint256 beforeShares, uint256 burned)
    {
        beforeShares = IERC4626(venue).balanceOf(address(this));
        if (beforeShares == 0 || IERC4626(venue).convertToAssets(beforeShares) != 0) return (0, beforeShares, 0);
        IERC20 a = IERC20(asset_);
        uint256 pre = a.balanceOf(address(this));
        IERC4626(venue).redeem(beforeShares, address(this), address(this));
        uint256 afterShares = IERC4626(venue).balanceOf(address(this));
        burned = beforeShares > afterShares ? beforeShares - afterShares : 0;
        got = a.balanceOf(address(this)) - pre;
        if (deferJournal) {
            if (burned == 0 && got != 0) revert InvalidVenueShareBurn();
        } else {
            _recordWithdrawal(venue, got, managedBasis, beforeShares, burned);
        }
    }

    function drainForRedemption(address[] calldata venues, uint256 need, address asset_, uint256 managedBasis)
        external
        delegated
        returns (uint256 gathered)
    {
        address[] memory queue = venues;
        (gathered,) = _drainForRedemption(queue, need, asset_, managedBasis);
    }

    function serveRedemption(uint256 requested, uint256 cdtIn, address settlementReceiver)
        external
        delegated
        returns (uint256 served, uint256 missed)
    {
        ICuratorRedemptionVaultState vault = ICuratorRedemptionVaultState(address(this));
        address engine = msg.sender;
        address servedAsset = IRedemptionServedAssetFacet(engine).servedAsset();
        uint8 servedDecimals = _servedAssetDecimals(engine, servedAsset);
        address asset_ = vault.asset();
        uint256 gathered;
        // Dollars this call reached and could not deliver. Money in venues that
        // the call had no gas to reach is not a miss: the curator did not fail.
        uint256 unreached;

        if (asset_ == servedAsset) {
            uint256 idle = vault.idleLedger();
            if (idle < requested) {
                uint256 len = vault.withdrawQueueLength();
                address[] memory venues = new address[](len);
                for (uint256 i; i < len; ++i) venues[i] = vault.withdrawQueue(i);
                uint8 pairedDecimals = S.layout().pairedDecimals;
                uint256 managedBasis = DecimalNormalizer.fromCanonical(
                    ICuratorRedemptionTrackedAum(vault.registry()).trackedAum(address(this)),
                    pairedDecimals,
                    Math.Rounding.Floor
                );
                (gathered, unreached) = _drainForRedemption(venues, requested - idle, asset_, managedBasis);
                idle += gathered;
            }
            served = requested < idle ? requested : idle;
        } else {
            uint256 balance = IERC20(servedAsset).balanceOf(address(this));
            served = requested < balance ? requested : balance;
        }

        served = DecimalNormalizer.fromCanonical(
            DecimalNormalizer.toCanonical(served, servedDecimals, Math.Rounding.Floor),
            servedDecimals,
            Math.Rounding.Floor
        );
        missed = requested - served;
        missed = missed > unreached ? missed - unreached : 0;
        uint256 maxAllocated = DecimalNormalizer.toCanonical(requested, servedDecimals, Math.Rounding.Floor);
        if (cdtIn > maxAllocated) cdtIn = maxAllocated;
        uint256 exactServedCdt = DecimalNormalizer.toCanonical(served, servedDecimals, Math.Rounding.Floor);
        uint256 cdtKeep = requested == 0 ? 0 : cdtIn.mulDiv(served, requested);
        if (cdtKeep > exactServedCdt) cdtKeep = exactServedCdt;
        vault.applyRedemptionState(engine, servedAsset, settlementReceiver, gathered, served, cdtKeep);
    }

    function _drainForRedemption(address[] memory venues, uint256 need, address asset_, uint256 managedBasis)
        private
        returns (uint256 gathered, uint256 unreached)
    {
        S.Layout storage s = S.layout();
        DrainState memory d = DrainState({need: need, gathered: 0, factCount: 0, start: 0, len: venues.length});
        if (d.len == 0) return (0, 0);
        address ledger = s.carryLedger;
        bool deferJournal = ledger != address(0);
        uint256 batchCapacity = d.len < 8 ? d.len : 8;
        ICuratorCarryLedger.WithdrawalFact[] memory facts = new ICuratorCarryLedger.WithdrawalFact[](batchCapacity);
        d.start = s.redemptionChildCursor % d.len;
        uint256 inspected;
        for (; inspected < d.len && d.need != 0 && d.factCount < batchCapacity; ++inspected) {
            uint256 index = d.start + inspected;
            if (index >= d.len) index -= d.len;
            address venue = venues[index];
            uint64 retryAt = s.venueRedemptionRetryAt[venue];
            if (retryAt != 0 && block.timestamp < retryAt) {
                _advanceRedemptionCursor(s, index, d.len);
                continue;
            }
            if (gasleft() < EXT_VIEW_GAS + FAILURE_AND_CURSOR_GAS + _journalTailReserve(d.factCount)) break;

            (bool viewOk, uint256 max) = _redemptionMaxWithdraw(venue);
            if (!viewOk) {
                _recordVenueRedemptionFailure(s, venue);
                _advanceRedemptionCursor(s, index, d.len);
                continue;
            }
            uint256 amt = d.need < max ? d.need : max;
            bytes memory data = max == 0
                ? abi.encodeCall(
                    CuratorRedemptionFacet.measuredRedeemWorthless, (venue, asset_, managedBasis, deferJournal)
                )
                : abi.encodeCall(
                    CuratorRedemptionFacet.measuredWithdraw, (venue, amt, asset_, managedBasis, deferJournal)
                );
            uint256 possibleFactCount = deferJournal ? d.factCount + 1 : d.factCount;
            uint256 requiredGas = REDEMPTION_VENUE_CALL_GAS + CALL_AND_EIP150_MARGIN + FAILURE_AND_CURSOR_GAS
                + _journalTailReserve(possibleFactCount);
            if (gasleft() < requiredGas) {
                _advanceRedemptionCursor(s, index, d.len);
                break;
            }
            (bool ok, bytes memory ret) = SELF.delegatecall{gas: REDEMPTION_VENUE_CALL_GAS}(data);
            _advanceRedemptionCursor(s, index, d.len);
            if (!ok || ret.length != 96) {
                _recordVenueRedemptionFailure(s, venue);
                continue;
            }

            (uint256 got, uint256 beforeShares, uint256 burned) = abi.decode(ret, (uint256, uint256, uint256));
            if (deferJournal && beforeShares != 0 && burned != 0) {
                _stageRedemptionFact(s, facts, d.factCount, venue, got, beforeShares, burned);
                ++d.factCount;
            }
            if (max != 0 && got == 0) {
                _recordVenueRedemptionFailure(s, venue);
                continue;
            }
            d.gathered += got;
            if (retryAt != 0) {
                delete s.venueRedemptionRetryAt[venue];
                emit VenueRedemptionRecovered(venue);
            }
            if (got >= d.need) d.need = 0;
            else d.need -= got;
        }
        // Stopped for gas or batch size with money still owed: what the venues
        // not reached hold is not counted as missed. Principal is the measure,
        // so it costs one storage read for each venue and no external call.
        if (d.need != 0) {
            for (; inspected < d.len && unreached < d.need; ++inspected) {
                uint256 index = d.start + inspected;
                if (index >= d.len) index -= d.len;
                // A venue in its failure delay is known to be stuck.
                if (block.timestamp >= s.venueRedemptionRetryAt[venues[index]]) {
                    unreached += s.venuePrincipal[venues[index]];
                }
            }
        }
        if (d.factCount != 0) _commitFacts(s, ledger, facts, d.factCount, managedBasis);
        gathered = d.gathered;
    }

    function _servedAssetDecimals(address engine, address servedToken) private view returns (uint8 decimals_) {
        (bool ok, bytes memory result) =
            engine.staticcall(abi.encodeCall(IRedemptionServedAssetFacet.servedAssetDecimals, ()));
        if (ok && result.length == 32) return abi.decode(result, (uint8));
        return IERC20Metadata(servedToken).decimals();
    }

    function _commitFacts(
        S.Layout storage s,
        address ledger,
        ICuratorCarryLedger.WithdrawalFact[] memory facts,
        uint256 factCount,
        uint256 managedBasis
    ) private {
        assembly ("memory-safe") { mstore(facts, factCount) }
        (uint256[] memory losses, uint256[] memory retiredBases) =
            ICuratorCarryLedger(ledger).recordVenueWithdrawalBatch(facts);
        for (uint256 i; i < factCount; ++i) {
            uint256 p = facts[i].basisBeforeNative;
            uint256 retired = retiredBases[i];
            if (retired > p || s.venuePrincipal[facts[i].venue] != p) revert InvalidVenueShareBurn();
            s.venuePrincipal[facts[i].venue] = p - retired;
            s.totalVenuePrincipal -= retired;
            _queue(s, losses[i], managedBasis == 0 ? p : managedBasis);
        }
        if (s.totalVenuePrincipal == 0 && s.pendingLoss == 0) {
            s.lossSlashBasis = 0;
            s.lossSlashCumulativeLoss = 0;
            s.lossSlashApplied = 0;
        }
    }

    function _recordWithdrawal(address venue, uint256 got, uint256 managedBasis, uint256 beforeShares, uint256 burned)
        private
    {
        if (beforeShares == 0) return;
        if (burned == 0) {
            if (got != 0) revert InvalidVenueShareBurn();
            return;
        }
        S.Layout storage s = S.layout();
        uint256 p = s.venuePrincipal[venue];
        address ledger = s.carryLedger;
        uint256 retired;
        uint256 realizedLoss;
        if (ledger != address(0)) {
            ICuratorCarryLedger.ReceiptPartition memory partition;
            (partition, retired) =
                ICuratorCarryLedger(ledger).recordVenueWithdrawal(venue, got, beforeShares, burned, p);
            realizedLoss = partition.realizedLoss;
        } else {
            retired = burned >= beforeShares ? p : p.mulDiv(burned, beforeShares);
            if (got < retired) realizedLoss = retired - got;
        }
        s.venuePrincipal[venue] = p - retired;
        s.totalVenuePrincipal -= retired;
        _queue(s, realizedLoss, managedBasis == 0 ? p : managedBasis);
        if (s.totalVenuePrincipal == 0 && s.pendingLoss == 0) {
            s.lossSlashBasis = 0;
            s.lossSlashCumulativeLoss = 0;
            s.lossSlashApplied = 0;
        }
    }

    function _stageRedemptionFact(
        S.Layout storage s,
        ICuratorCarryLedger.WithdrawalFact[] memory facts,
        uint256 index,
        address venue,
        uint256 got,
        uint256 beforeShares,
        uint256 burned
    ) private view {
        facts[index] = ICuratorCarryLedger.WithdrawalFact({
            venue: venue,
            received: got,
            claimUnitsBefore: beforeShares,
            claimUnitsBurned: burned,
            basisBeforeNative: s.venuePrincipal[venue]
        });
    }

    function _advanceRedemptionCursor(S.Layout storage s, uint256 index, uint256 len) private {
        uint256 next = index + 1;
        s.redemptionChildCursor = next == len ? 0 : next;
    }

    /// @dev Reserves the CuratorVault settlement tail plus a conservative
    ///      cold-journal allowance for every fact that would be committed if
    ///      the next child succeeds. The caller checks `factCount + 1` before
    ///      entering a child, so journal work cannot grow behind a fixed floor.
    function _journalTailReserve(uint256 factCount) private pure returns (uint256) {
        return POST_REDEMPTION_TAIL_GAS + JOURNAL_BASE_GAS + JOURNAL_GAS_PER_FACT * factCount;
    }

    function _redemptionMaxWithdraw(address venue) private view returns (bool ok, uint256 max) {
        if (venue.code.length == 0) return (false, 0);
        bytes memory ret;
        (ok, ret) = venue.staticcall{gas: EXT_VIEW_GAS}(abi.encodeCall(IERC4626.maxWithdraw, (address(this))));
        if (!ok || ret.length != 32) return (false, 0);
        max = abi.decode(ret, (uint256));
    }

    function _recordVenueRedemptionFailure(S.Layout storage s, address venue) private {
        uint64 retryAt = uint64(block.timestamp + REDEMPTION_RETRY_DELAY);
        s.venueRedemptionRetryAt[venue] = retryAt;
        emit VenueRedemptionFailed(venue, retryAt);
    }

    function _queue(S.Layout storage s, uint256 loss, uint256 basis) private {
        if (loss == 0) return;
        if (s.pendingLoss == 0) {
            s.pendingLossCurator = s.curatorConsented ? s.curator : address(0);
            s.pendingLossAffiliate = s.affiliateConsented ? s.affiliate : address(0);
        }
        if (s.lossSlashBasis == 0) {
            s.lossSlashBasis = basis == 0 ? loss : basis;
            ++s.bondLossNonce;
        }
        s.lossSlashCumulativeLoss += loss;
        s.pendingLoss += loss;
        s.pendingLossRatioWad += loss.mulDiv(WAD, s.lossSlashBasis);
        emit CuratorLossQueued(loss, s.lossSlashBasis, s.pendingLoss);
    }
}
