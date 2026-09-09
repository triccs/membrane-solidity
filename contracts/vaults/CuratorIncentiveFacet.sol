// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC4626} from "@openzeppelin/contracts/interfaces/IERC4626.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ICuratorRegistry} from "../interfaces/ICuratorRegistry.sol";
import {IPointsAwardable, PointsSystem} from "../PointsSystem.sol";
import {CuratorIncentiveStorage as S} from "./CuratorIncentiveStorage.sol";

interface ICuratorIncentiveVaultView {
    function asset() external view returns (address);
    function balanceOf(address) external view returns (uint256);
    function convertToAssets(uint256) external view returns (uint256);
}

interface ICuratorIncentiveRegistryView {
    function incentivesEnabled(address vault) external view returns (bool);
}

interface ICuratorAffiliatePoints {
    function awardCuratorAffiliateFee(address affiliate, address curator, uint256 dollarValue, uint256 skinRatioWad)
        external;
}

interface ICuratorExactLossRegistry {
    function bondOf(address vault) external view returns (uint256);
    function slashAmountOnLoss(address vault, uint256 amount, uint256 lossRatioWad) external returns (uint256 slashed);
}

interface ICdpCuratorCoveragePoke {
    function venueCoverageClaimedBy(address owner_, address venue) external view returns (uint256);
    function accrue(address positionOwner, uint256[] calldata positionIds) external;
}

contract CuratorIncentiveFacet {
    using Math for uint256;
    using SafeERC20 for IERC20;
    uint256 private constant WAD = 1e18;
    uint256 private constant EPOCH = 30 days;
    uint256 private constant K = 3;
    uint256 private constant EXT_VIEW_GAS = 40_000;
    uint256 private constant ACCRUE_POKE_GAS = 800_000;
    address private immutable SELF = address(this);

    event CuratorAffiliateSet(address indexed affiliate, uint256 shareWad);
    event CuratorAffiliateProposed(address indexed affiliate, uint256 shareWad);
    event CuratorProposed(address indexed curator);
    event CuratorFeeBuffered(uint256 indexed epoch, uint256 amount, uint256 bufferTotal);
    event CuratorFeeDeclared(uint256 feeWad, uint64 validAt);
    event CuratorFeeSet(uint256 feeWad);
    event CuratorFeeSettled(address indexed curator, uint256 amount);
    event CuratorAffiliateFeeSettled(address indexed affiliate, uint256 amount);
    event RealizedLoss(uint256 loss, uint256 ratio, uint256 absorbed);
    event CuratorLossQueued(uint256 loss, uint256 basis, uint256 total);
    event CuratorLossSlashSucceeded(uint256 loss, uint256 ratio);
    event BufferedFeesWithdrawn(
        address indexed curator, address indexed affiliate, uint256 amount, uint256 throughEpoch
    );

    error OnlyDelegateCall();
    error BufferOutstanding();
    error PendingLoss();
    error FeeTooHigh();
    error CuratorFeeTooHigh();
    error NotPendingCurator();
    error NotPendingAffiliate();
    error InvalidAffiliate();
    error NotActiveCurator();
    error NotActiveAffiliate();
    error ActiveVenuePrincipal();
    error InvalidVenueShareBurn();
    error UnretiredVenuePosition(address venue);
    error MissingVenue(address venue);

    modifier delegated() {
        if (address(this) == SELF) revert OnlyDelegateCall();
        _;
    }

    function initialize() external delegated {
        S.layout().epochZero = uint64(block.timestamp);
    }

    function pokeCoverage(address cdp, address owner_) external delegated {
        if (cdp == address(0) || cdp.code.length == 0) return;
        uint256 positionId;
        try ICdpCuratorCoveragePoke(cdp).venueCoverageClaimedBy{gas: EXT_VIEW_GAS}(owner_, address(this)) returns (
            uint256 id
        ) {
            positionId = id;
        } catch {
            return;
        }
        if (positionId == 0) return;
        uint256[] memory ids = new uint256[](1);
        ids[0] = positionId;
        try ICdpCuratorCoveragePoke(cdp).accrue{gas: ACCRUE_POKE_GAS}(owner_, ids) {} catch {}
    }

    function setCurator(address next) external delegated returns (bool applied) {
        if (next != address(0) && next != msg.sender) {
            S.layout().pendingCurator = next;
            emit CuratorProposed(next);
            return false;
        }
        _setCurator(S.layout(), next);
        return true;
    }

    function acceptCurator() external delegated returns (address next) {
        S.Layout storage s = S.layout();
        next = s.pendingCurator;
        if (next == address(0) || msg.sender != next) revert NotPendingCurator();
        s.pendingCurator = address(0);
        s.pendingAffiliate = address(0);
        s.pendingAffiliateShareWad = 0;
        _setCurator(s, next);
    }

    function _setCurator(S.Layout storage s, address next) private {
        if (s.feeBufferLedger != 0) revert BufferOutstanding();
        if (s.pendingLoss != 0) revert PendingLoss();
        if (s.curator != address(0) && next != s.curator && s.totalVenuePrincipal != 0) {
            revert ActiveVenuePrincipal();
        }
        s.pendingCurator = address(0);
        s.pendingAffiliate = address(0);
        s.pendingAffiliateShareWad = 0;
        s.curator = next;
        s.curatorConsented = next != address(0);
        s.affiliate = address(0);
        s.affiliateConsented = false;
        s.affiliateShareWad = 0;
        s.curatorTwShares = 0;
        s.skinLastTs = uint64(block.timestamp);
        emit CuratorAffiliateSet(address(0), 0);
    }

    function renounceCurator() external delegated {
        S.Layout storage s = S.layout();
        if (msg.sender == address(0) || msg.sender != s.curator || !s.curatorConsented) revert NotActiveCurator();
        if (s.totalVenuePrincipal != 0) revert ActiveVenuePrincipal();
        s.curatorConsented = false;
        s.pendingCurator = address(0);
        s.pendingAffiliate = address(0);
        s.pendingAffiliateShareWad = 0;
        // Existing buckets retain their historical payees, but neither role
        // receives future fees or loss attribution after consent is revoked.
        s.affiliateConsented = false;
        s.affiliateShareWad = 0;
    }

    function setCuratorAffiliate(address next, uint256 share) external delegated {
        if (next == address(0) || share == 0) {
            S.Layout storage s = S.layout();
            s.pendingAffiliate = address(0);
            s.pendingAffiliateShareWad = 0;
            _setAffiliate(s, address(0), 0);
            return;
        }
        if (share > WAD) revert FeeTooHigh();
        if (next == address(0) || next == S.layout().curator) revert InvalidAffiliate();
        S.layout().pendingAffiliate = next;
        S.layout().pendingAffiliateShareWad = share;
        emit CuratorAffiliateProposed(next, share);
    }

    function acceptCuratorAffiliate() external delegated returns (address next, uint256 share) {
        S.Layout storage s = S.layout();
        next = s.pendingAffiliate;
        share = s.pendingAffiliateShareWad;
        if (next == address(0) || msg.sender != next) revert NotPendingAffiliate();
        s.pendingAffiliate = address(0);
        s.pendingAffiliateShareWad = 0;
        _setAffiliate(s, next, share);
    }

    function renounceCuratorAffiliate() external delegated {
        S.Layout storage s = S.layout();
        if (msg.sender == address(0) || msg.sender != s.affiliate || !s.affiliateConsented) {
            revert NotActiveAffiliate();
        }
        if (s.totalVenuePrincipal != 0) revert ActiveVenuePrincipal();
        s.affiliateConsented = false;
        s.affiliateShareWad = 0;
        s.pendingAffiliate = address(0);
        s.pendingAffiliateShareWad = 0;
    }

    function _setAffiliate(S.Layout storage s, address next, uint256 share) private {
        if (share > WAD) revert FeeTooHigh();
        if (next != address(0) && next == s.curator) revert InvalidAffiliate();
        if (s.feeBufferLedger != 0) revert BufferOutstanding();
        if (s.pendingLoss != 0) revert PendingLoss();
        if (s.affiliate != address(0) && next != s.affiliate && s.totalVenuePrincipal != 0) {
            revert ActiveVenuePrincipal();
        }
        s.affiliate = next;
        s.affiliateConsented = next != address(0);
        s.affiliateShareWad = share;
        emit CuratorAffiliateSet(next, share);
    }

    function checkpointSkin(uint256 held, uint256 heldAfter) external delegated {
        _age(S.layout(), held);
        S.Layout storage s = S.layout();
        if (heldAfter < s.curatorTwShares) s.curatorTwShares = heldAfter;
    }

    function declareCuratorFee(uint256 feeWad) external delegated {
        if (feeWad > WAD) revert CuratorFeeTooHigh();
        S.Layout storage s = S.layout();
        if (feeWad <= s.curatorFeeWad) {
            s.curatorFeeWad = feeWad;
            s.pendingCuratorFeeValue = 0;
            s.pendingCuratorFeeValidAt = 0;
            emit CuratorFeeSet(feeWad);
        } else {
            uint64 validAt = uint64(block.timestamp + 7 days);
            s.pendingCuratorFeeValue = uint192(feeWad);
            s.pendingCuratorFeeValidAt = validAt;
            emit CuratorFeeDeclared(feeWad, validAt);
        }
    }

    function applyCuratorFee() external delegated {
        S.Layout storage s = S.layout();
        uint64 validAt = s.pendingCuratorFeeValidAt;
        if (validAt != 0 && block.timestamp >= validAt) {
            uint256 feeWad = uint256(s.pendingCuratorFeeValue);
            s.curatorFeeWad = feeWad;
            s.pendingCuratorFeeValue = 0;
            s.pendingCuratorFeeValidAt = 0;
            emit CuratorFeeSet(feeWad);
        }
    }

    function settleFees(uint256 actual, uint256 ta, uint256 gain, address registry, uint8 decimals_)
        external
        delegated
        returns (uint256 buffered)
    {
        S.Layout storage s = S.layout();
        (address c, address aff, uint256 maturedC, uint256 maturedA) = _release(s);
        if (actual != 0 && s.curator != address(0) && s.curatorConsented) {
            c = s.curator;
            aff = s.affiliate;
            uint256 ag = aff == address(0) || !s.affiliateConsented ? 0 : actual.mulDiv(s.affiliateShareWad, WAD);
            uint256 cg = actual - ag;
            uint256 cp = cg;
            uint256 ap = ag;
            address ps = ICuratorRegistry(registry).pointsSystem();
            if (ps.code.length != 0) {
                uint256 held = ICuratorIncentiveVaultView(address(this)).balanceOf(c);
                _age(s, held);
                uint256 sv = s.curatorTwShares == 0
                    ? 0
                    : ICuratorIncentiveVaultView(address(this)).convertToAssets(s.curatorTwShares);
                uint256 skin = ta == 0 ? 0 : sv.mulDiv(WAD, ta);
                uint256 gr = ta == 0 ? 0 : gain.mulDiv(WAD, ta);
                try IPointsAwardable(ps).awardCuratorFee(c, _wadValue(cg, decimals_), skin, gr) {
                    if (cg != 0) {
                        try IPointsAwardable(ps).sacrificeRatioWad(c, PointsSystem.Class.RiskManager) returns (
                            uint256 r
                        ) {
                            cp -= cg.mulDiv(r, WAD);
                        } catch {}
                    }
                } catch {}
                if (ag != 0) {
                    try ICuratorAffiliatePoints(ps).awardCuratorAffiliateFee(aff, c, _wadValue(ag, decimals_), skin) {
                        try IPointsAwardable(ps).sacrificeRatioWad(aff, PointsSystem.Class.RiskManager) returns (
                            uint256 r
                        ) {
                            ap -= ag.mulDiv(r, WAD);
                        } catch {}
                    } catch {}
                }
            }
            buffered = cp + ap;
            _buffer(s, cp, ap);
            emit CuratorFeeSettled(c, cp);
            if (ag != 0) emit CuratorAffiliateFeeSettled(aff, ap);
        }
        IERC20 a = IERC20(ICuratorIncentiveVaultView(address(this)).asset());
        if (maturedC != 0) a.safeTransfer(c, maturedC);
        if (maturedA != 0) a.safeTransfer(aff, maturedA);
    }

    function releaseMatured() external delegated returns (address, address, uint256, uint256) {
        return _release(S.layout());
    }

    function withdrawBufferedFees(uint256) external delegated returns (uint256 paid) {
        S.Layout storage s = S.layout();
        if (s.pendingLoss != 0) return 0;
        (address c, address aff, uint256 ca, uint256 aa) = _release(s);
        paid = ca + aa;
        IERC20 a = IERC20(ICuratorIncentiveVaultView(address(this)).asset());
        if (ca != 0) a.safeTransfer(c, ca);
        if (aa != 0) a.safeTransfer(aff, aa);
        if (paid != 0) emit BufferedFeesWithdrawn(c, aff, paid, _epoch(s));
    }

    function _recordSupply(address venue, uint256 assets, uint256 shares, uint256 managedBasis) private {
        S.Layout storage s = S.layout();
        if (shares == 0) {
            _queue(s, assets, managedBasis);
        } else {
            s.venuePrincipal[venue] += assets;
            s.totalVenuePrincipal += assets;
        }
    }

    function measuredSupply(address venue, uint256 amount, address asset_, uint256 managedBasis)
        external
        delegated
        returns (uint256 supplied)
    {
        IERC20 a = IERC20(asset_);
        uint256 preAssets = a.balanceOf(address(this));
        uint256 preShares = IERC4626(venue).balanceOf(address(this));
        a.forceApprove(venue, amount);
        IERC4626(venue).deposit(amount, address(this));
        a.forceApprove(venue, 0);
        supplied = preAssets - a.balanceOf(address(this));
        if (supplied != 0) {
            uint256 minted = IERC4626(venue).balanceOf(address(this)) - preShares;
            _recordSupply(venue, supplied, minted, managedBasis);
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
        uint256 retired = burned >= beforeShares ? p : p.mulDiv(burned, beforeShares);
        s.venuePrincipal[venue] = p - retired;
        s.totalVenuePrincipal -= retired;
        if (got < retired) {
            _queue(s, retired - got, managedBasis == 0 ? p : managedBasis);
        }
        // A later lossless retirement can close an incident after its final
        // loss batch was already processed. Clear the historical basis only
        // once no deployed principal and no unprocessed loss remain.
        if (s.totalVenuePrincipal == 0 && s.pendingLoss == 0) {
            s.lossSlashBasis = 0;
            s.lossSlashCumulativeLoss = 0;
            s.lossSlashApplied = 0;
        }
    }

    function measuredWithdraw(address venue, uint256 amount, address asset_, uint256 managedBasis)
        external
        delegated
        returns (uint256 got)
    {
        IERC20 a = IERC20(asset_);
        uint256 pre = a.balanceOf(address(this));
        uint256 beforeShares = IERC4626(venue).balanceOf(address(this));
        IERC4626(venue).withdraw(amount, address(this), address(this));
        uint256 afterShares = IERC4626(venue).balanceOf(address(this));
        uint256 burned = beforeShares > afterShares ? beforeShares - afterShares : 0;
        got = a.balanceOf(address(this)) - pre;
        _recordWithdrawal(venue, got, managedBasis, beforeShares, burned);
    }

    function measuredRedeemWorthless(address venue, address asset_, uint256 managedBasis)
        external
        delegated
        returns (uint256 got)
    {
        uint256 beforeShares = IERC4626(venue).balanceOf(address(this));
        if (beforeShares == 0) return 0;
        if (IERC4626(venue).convertToAssets(beforeShares) != 0) return 0;
        IERC20 a = IERC20(asset_);
        uint256 pre = a.balanceOf(address(this));
        IERC4626(venue).redeem(beforeShares, address(this), address(this));
        uint256 afterShares = IERC4626(venue).balanceOf(address(this));
        uint256 burned = beforeShares > afterShares ? beforeShares - afterShares : 0;
        got = a.balanceOf(address(this)) - pre;
        _recordWithdrawal(venue, got, managedBasis, beforeShares, burned);
    }

    function requireVenueRetired(address venue) external view delegated {
        if (!_venueRetired(S.layout(), venue)) revert MissingVenue(venue);
    }

    function requireNoVenuePositions(address[] calldata venues) external view delegated {
        S.Layout storage s = S.layout();
        for (uint256 i; i < venues.length; ++i) {
            address venue = venues[i];
            if (!_venueRetired(s, venue)) revert UnretiredVenuePosition(venue);
        }
    }

    function _venueRetired(S.Layout storage s, address venue) private view returns (bool) {
        if (venue.code.length == 0) return false;
        (bool ok, bytes memory ret) = venue.staticcall(abi.encodeCall(IERC20.balanceOf, (address(this))));
        return ok && ret.length >= 32 && abi.decode(ret, (uint256)) == 0 && s.venuePrincipal[venue] == 0;
    }

    function processLoss(address registry) external delegated returns (uint256 absorbed, bool complete) {
        S.Layout storage s = S.layout();
        uint256 loss = s.pendingLoss;
        if (loss == 0) return (0, true);
        uint256 ratio = s.pendingLossRatioWad;
        if (ratio > WAD) ratio = WAD;
        ICuratorExactLossRegistry exact = ICuratorExactLossRegistry(registry);
        // `bondOf + already applied` makes bond posted during an open incident
        // join the same liability. The fixed vault-wide loss basis survives
        // venue ordering and separate exits until all snapshotted principal is
        // retired, so equivalent losses cannot be diluted by fragmentation.
        uint256 incidentBond = exact.bondOf(address(this)) + s.lossSlashApplied;
        uint256 cumulativeLoss = s.lossSlashCumulativeLoss;
        uint256 basis = s.lossSlashBasis;
        uint256 target = cumulativeLoss >= basis ? incidentBond : incidentBond.mulDiv(cumulativeLoss, basis);
        uint256 due = target > s.lossSlashApplied ? target - s.lossSlashApplied : 0;
        uint256 slashed = exact.slashAmountOnLoss(address(this), due, ratio);
        s.lossSlashApplied += slashed;
        emit CuratorLossSlashSucceeded(loss, ratio);
        address ps = ICuratorRegistry(registry).pointsSystem();
        if (ps != address(0) && ICuratorIncentiveRegistryView(registry).incentivesEnabled(address(this))) {
            if (ps.code.length == 0) revert PendingLoss();
            if (s.curator != address(0) && s.curatorConsented) {
                IPointsAwardable(ps).reportCuratorLoss(s.curator, ratio);
            }
            if (s.affiliate != address(0) && s.affiliate != s.curator && s.affiliateConsented) {
                IPointsAwardable(ps).reportCuratorLoss(s.affiliate, ratio);
            }
        }
        absorbed = _absorb(s, loss);
        emit RealizedLoss(loss, ratio, absorbed);
        s.pendingLoss = 0;
        s.pendingLossRatioWad = 0;
        if (s.totalVenuePrincipal == 0) {
            s.lossSlashBasis = 0;
            s.lossSlashCumulativeLoss = 0;
            s.lossSlashApplied = 0;
        }
        complete = true;
    }

    function _epoch(S.Layout storage s) private view returns (uint256) {
        return (block.timestamp - uint256(s.epochZero)) / EPOCH;
    }

    function _age(S.Layout storage s, uint256 held) private {
        uint256 last = s.skinLastTs;
        if (last == 0) {
            s.skinLastTs = uint64(block.timestamp);
            return;
        }
        uint256 dt = block.timestamp - last;
        if (dt == 0) return;
        uint256 w = EPOCH * K;
        uint256 old = s.curatorTwShares;
        if (dt >= w) s.curatorTwShares = held;
        else if (held >= old) s.curatorTwShares = old + (held - old).mulDiv(dt, w);
        else s.curatorTwShares = old - (old - held).mulDiv(dt, w);
        s.skinLastTs = uint64(block.timestamp);
    }

    function _wadValue(uint256 amount, uint8 d) private pure returns (uint256) {
        if (d <= 18) return amount * (10 ** (18 - d));
        if (d > 95) return 0;
        return amount / (10 ** (d - 18));
    }

    function _buffer(S.Layout storage s, uint256 c, uint256 a) private {
        uint256 amount = c + a;
        if (amount == 0) return;
        uint256 e = _epoch(s);
        S.Bucket storage b = s.buckets[e % 4];
        uint64 key = uint64(e + 1);
        if (b.epochPlusOne != 0 && b.epochPlusOne != key) {
            s.vestedCurator += b.curatorAmount;
            s.vestedAffiliate += b.affiliateAmount;
            delete s.buckets[e % 4];
        }
        b.epochPlusOne = key;
        b.curatorAmount += c;
        b.affiliateAmount += a;
        s.feeBufferLedger += amount;
        emit CuratorFeeBuffered(e, amount, s.feeBufferLedger);
    }

    function _release(S.Layout storage s) private returns (address, address, uint256 c, uint256 a) {
        uint256 e = _epoch(s);
        c = s.vestedCurator;
        a = s.vestedAffiliate;
        s.vestedCurator = 0;
        s.vestedAffiliate = 0;
        for (uint256 i; i < 4; ++i) {
            S.Bucket storage b = s.buckets[i];
            if (b.epochPlusOne != 0 && e >= uint256(b.epochPlusOne) - 1 + K) {
                c += b.curatorAmount;
                a += b.affiliateAmount;
                delete s.buckets[i];
            }
        }
        s.feeBufferLedger -= c + a;
        return (s.curator, s.affiliate, c, a);
    }

    function _queue(S.Layout storage s, uint256 loss, uint256 basis) private {
        if (loss == 0) return;
        if (s.lossSlashBasis == 0) s.lossSlashBasis = basis == 0 ? loss : basis;
        s.lossSlashCumulativeLoss += loss;
        s.pendingLoss += loss;
        uint256 ratio = loss.mulDiv(WAD, s.lossSlashBasis);
        s.pendingLossRatioWad += ratio;
        emit CuratorLossQueued(loss, s.lossSlashBasis, s.pendingLoss);
    }

    function _absorb(S.Layout storage s, uint256 amount) private returns (uint256 absorbed) {
        absorbed = amount < s.feeBufferLedger ? amount : s.feeBufferLedger;
        uint256 rem = absorbed;
        uint256 total = s.vestedCurator + s.vestedAffiliate;
        uint256 take = rem < total ? rem : total;
        uint256 at = total == 0 ? 0 : take.mulDiv(s.vestedAffiliate, total);
        s.vestedAffiliate -= at;
        s.vestedCurator -= take - at;
        rem -= take;
        for (uint256 pass; pass < 4 && rem != 0; ++pass) {
            uint256 slot = type(uint256).max;
            uint64 oldest = type(uint64).max;
            for (uint256 i; i < 4; ++i) {
                uint64 key = s.buckets[i].epochPlusOne;
                if (key != 0 && key < oldest) {
                    oldest = key;
                    slot = i;
                }
            }
            if (slot == type(uint256).max) break;
            S.Bucket storage b = s.buckets[slot];
            total = b.curatorAmount + b.affiliateAmount;
            take = rem < total ? rem : total;
            at = take.mulDiv(b.affiliateAmount, total);
            b.affiliateAmount -= at;
            b.curatorAmount -= take - at;
            rem -= take;
            if (b.curatorAmount == 0 && b.affiliateAmount == 0) delete s.buckets[slot];
        }
        s.feeBufferLedger -= absorbed;
    }
}
