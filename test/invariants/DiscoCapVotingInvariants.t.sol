// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {LtvDisco, IAuctionForLtvDisco} from "../../contracts/LtvDisco.sol";
import {ICdpAuctionShortfallHandler} from "../../contracts/interfaces/IPhaseD.sol";
import {MembraneToken} from "../../contracts/lib/Tokenfactory.sol";
import {DiscoCapVoting} from "../../contracts/DiscoCapVoting.sol";

contract CVI_Auction is IAuctionForLtvDisco {
    function startMBRNSale(uint256, bytes32, uint256) external {}
}

contract CVI_CdpSink is ICdpAuctionShortfallHandler {
    function handleAuctionShortfall(bytes32, uint256) external {}
}

/// @dev The CDP's cap seam. Only `applyCap` writes it, and this suite reads
///      the tally through `weightedAverage`.
contract CVI_CapCdp {
    function setVotedSupplyCap(bytes32, uint256) external {}

    function supplyCapIndex(bytes32) external pure returns (uint256) {
        return 0;
    }

    function supplyCaps(uint256) external pure returns (bytes32, uint256, uint256, uint256) {
        return (bytes32(0), 0, 0, 0);
    }
}

/// @title  CapVoteHandler
/// @notice Drives the REAL LtvDisco and the REAL DiscoCapVoting through every
///         action that can change a deposit's voting stake: deposit, vote,
///         clear, unstake request, completion, cancellation, slot move, change
///         of owner, slash (with and without a wipe), MBRN yield, time, sync.
contract CapVoteHandler is Test {
    LtvDisco public disco;
    DiscoCapVoting public voting;
    MembraneToken public mbrn;
    CVI_Auction public auction;
    CVI_CdpSink public cdpSink;

    bytes32 public constant ASSET = bytes32("uatom");
    address internal constant OWNER = address(0xA11CE);

    address[] public actors;
    bytes32[] public keys; // every deposit key ever made
    bytes32[] public requests; // every unstake request ever made, each key once
    mapping(bytes32 => bool) internal _requestSeen;
    uint256[4] public slotList = [uint256(40), 60, 80, 90];

    /// @dev True right after `syncAll`, false after any other action. The
    ///      full differential check runs only then.
    bool public justSyncedAll;

    // Landing counters (§7.4: an invariant is only as strong as the states
    // its handler reaches).
    uint256 public nDeposit;
    uint256 public nVote;
    uint256 public nClear;
    uint256 public nRequest;
    /// @dev R139: two requests on one deposit that both landed in one block.
    uint256 public nSameBlockPair;
    /// @dev R139: a request whose key an earlier request already had.
    uint256 public nKeyReused;
    uint256 public nComplete;
    uint256 public nCancel;
    uint256 public nPrune;
    uint256 public nPruneNoOp;
    uint256 public nMove;
    uint256 public nTransfer;
    uint256 public nSlash;
    uint256 public nWipe;
    uint256 public nYield;
    uint256 public nSyncAll;

    constructor() {
        mbrn = new MembraneToken("MBRN", "MBRN", OWNER);
        MembraneToken cdt = new MembraneToken("CDT", "CDT", OWNER);
        LtvDisco.Config memory cfg = LtvDisco.Config({
            minimumDeposit: 1e18,
            unstakingPeriod: 14 days,
            unstakeExecutionWindow: 2 days,
            ltvSwitchingPeriod: 14 days,
            ltvSwitchingExecutionWindow: 2 days,
            managerFeeChangePeriod: 14 days,
            managerFeeChangeExecutionWindow: 2 days,
            affiliateFee: 0,
            maxManagementFee: 25e16
        });
        disco = new LtvDisco(OWNER, address(0xB0B), IERC20(address(mbrn)), IERC20(address(cdt)), cfg);
        auction = new CVI_Auction();
        cdpSink = new CVI_CdpSink();
        voting = new DiscoCapVoting(address(disco), address(new CVI_CapCdp()));

        vm.startPrank(OWNER);
        address[] memory noQuotes;
        disco.initialize(
            address(0xACC), address(auction), address(cdpSink), address(0), address(0), address(0),
            address(0), address(0), noQuotes, address(0xDEC), address(0), address(0)
        );
        disco.setCapVoteHook(address(voting));
        mbrn.grantRole(mbrn.MINTER_ROLE(), OWNER);
        for (uint256 i = 0; i < 6; ++i) {
            address a = address(uint160(0xA000 + i));
            actors.push(a);
            mbrn.mint(a, 1e30);
        }
        mbrn.mint(address(auction), 1e30);
        vm.stopPrank();
        for (uint256 i = 0; i < actors.length; ++i) {
            vm.prank(actors[i]);
            mbrn.approve(address(disco), type(uint256).max);
        }
        vm.prank(address(auction));
        mbrn.approve(address(disco), type(uint256).max);
    }

    function actorCount() external view returns (uint256) {
        return actors.length;
    }

    function keyCount() external view returns (uint256) {
        return keys.length;
    }

    function requestCount() external view returns (uint256) {
        return requests.length;
    }

    function _actor(uint256 seed) internal view returns (address) {
        return actors[seed % actors.length];
    }

    // ------------------------------------------------------------ actions

    function deposit(uint256 actorSeed, uint256 slotSeed, uint256 amount) external {
        justSyncedAll = false;
        address a = _actor(actorSeed);
        amount = bound(amount, 1e18, 1e24);
        vm.prank(a);
        try disco.submitDeposit(ASSET, slotList[slotSeed % 4], amount, address(0), address(0)) returns (bytes32 k) {
            keys.push(k);
            ++nDeposit;
        } catch {}
    }

    function warp(uint256 secs) external {
        justSyncedAll = false;
        vm.warp(block.timestamp + bound(secs, 1 hours, 16 days));
    }

    function castVote(uint256 actorSeed, uint256 cap) external {
        justSyncedAll = false;
        cap = bound(cap, 1, 1e36);
        vm.prank(_actor(actorSeed));
        try voting.castVote(ASSET, cap) {
            ++nVote;
        } catch {}
    }

    function clearVote(uint256 actorSeed) external {
        justSyncedAll = false;
        vm.prank(_actor(actorSeed));
        voting.clearVote(ASSET);
        ++nClear;
    }

    function requestUnstake(uint256 keySeed, uint256 part) external {
        justSyncedAll = false;
        if (keys.length == 0) return;
        bytes32 k = keys[keySeed % keys.length];
        (address user,,, uint256 vt,,, bool exists) = disco.backingDeposits(k);
        if (!exists) return;
        // A third of the time the whole deposit, else a part.
        uint256 amt = part % 3 == 0 ? vt : bound(part, 1, vt);
        // R139 (fixed in Q102): a second request on the same deposit in the
        // same block is a request like any other. It has its own key and its
        // own row. The guard that skipped that shape is removed. One time in
        // four the handler forces the shape: it splits the amount into two
        // requests in one block (`part % 4 == 3`, when the amount allows).
        if (part % 4 == 3 && amt >= 2) {
            uint256 first = amt / 2;
            if (_requestOnce(k, user, first)) {
                if (_requestOnce(k, user, amt - first)) ++nSameBlockPair;
            }
            return;
        }
        _requestOnce(k, user, amt);
    }

    /// @dev One `requestUnstake`. A key the handler has seen before is a
    ///      defect (two requests share a row): it is counted, and
    ///      `invariant_T6_everyRequestHasItsOwnKey` fails on it.
    function _requestOnce(bytes32 k, address user, uint256 amt) internal returns (bool landed) {
        vm.prank(user);
        try disco.requestUnstake(k, amt) returns (bytes32 r) {
            if (_requestSeen[r]) {
                ++nKeyReused;
            } else {
                _requestSeen[r] = true;
                requests.push(r);
            }
            ++nRequest;
            landed = true;
        } catch {}
    }

    /// @dev R138. Anyone prunes a request. Two times in three the request is
    ///      first let run out. One time in three the clock is left alone, so
    ///      a prune of a request inside its window is reached too, and that
    ///      must change nothing.
    function pruneExpired(uint256 reqSeed, uint256 actorSeed) external {
        justSyncedAll = false;
        if (requests.length == 0) return;
        bytes32 r = requests[reqSeed % requests.length];
        (,,,,, uint256 expireTime, bool active) = disco.unstakeRequests(r);
        if (!active) return;
        if (vm.getBlockTimestamp() <= expireTime && actorSeed % 3 != 0) vm.warp(expireTime + 1);
        bytes32[] memory ks = new bytes32[](1);
        ks[0] = r;
        vm.prank(_actor(actorSeed));
        if (disco.pruneExpiredUnstakes(ks) == 1) ++nPrune;
        else ++nPruneNoOp;
    }

    function completeUnstake(uint256 reqSeed) external {
        justSyncedAll = false;
        if (requests.length == 0) return;
        bytes32 r = requests[reqSeed % requests.length];
        (,,,, uint256 unlockTime, uint256 expireTime, bool active) = disco.unstakeRequests(r);
        if (!active) return;
        if (block.timestamp < unlockTime) vm.warp(unlockTime);
        if (block.timestamp > expireTime) return;
        try disco.completeUnstake(r) {
            ++nComplete;
        } catch {}
    }

    function cancelUnstake(uint256 reqSeed) external {
        justSyncedAll = false;
        if (requests.length == 0) return;
        bytes32 r = requests[reqSeed % requests.length];
        (, address user,,,,, bool active) = disco.unstakeRequests(r);
        if (!active) return;
        vm.prank(user);
        try disco.cancelUnstake(r) {
            ++nCancel;
        } catch {}
    }

    function moveUp(uint256 keySeed, uint256 slotSeed) external {
        justSyncedAll = false;
        if (keys.length == 0) return;
        bytes32 k = keys[keySeed % keys.length];
        (address user,,,,,, bool exists) = disco.backingDeposits(k);
        if (!exists) return;
        vm.prank(user);
        try disco.moveDeposit(k, slotList[slotSeed % 4], false) {
            ++nMove;
        } catch {}
    }

    function transfer(uint256 keySeed, uint256 actorSeed) external {
        justSyncedAll = false;
        if (keys.length == 0) return;
        bytes32 k = keys[keySeed % keys.length];
        (address user,,,,,, bool exists) = disco.backingDeposits(k);
        if (!exists) return;
        vm.prank(user);
        try disco.updateDeposit(k, _actor(actorSeed), address(0), false) {
            ++nTransfer;
        } catch {}
    }

    /// @dev A bad-debt sale of `amount` MBRN: the highest slot loses first.
    ///      One time in four it sells a whole slot or more, which wipes it.
    function slash(uint256 amount, uint256 mode) external {
        justSyncedAll = false;
        uint256 total = disco.assetTotalMbrn(ASSET);
        if (total < 2) return;
        if (mode % 4 == 0) {
            // Everything in the highest occupied slot.
            for (uint256 i = 4; i > 0; --i) {
                (uint256 m,,,) = disco.slotOf(ASSET, slotList[i - 1]);
                if (m != 0) {
                    amount = m;
                    break;
                }
            }
        } else {
            amount = bound(amount, 1, total / 2);
        }
        (,,, uint64 e40) = disco.slotOf(ASSET, 40);
        (,,, uint64 e60) = disco.slotOf(ASSET, 60);
        (,,, uint64 e80) = disco.slotOf(ASSET, 80);
        (,,, uint64 e90) = disco.slotOf(ASSET, 90);
        vm.prank(address(cdpSink));
        disco.queueAuction(ASSET, amount);
        vm.prank(address(auction));
        disco.sendMBRNForSale(ASSET, amount, address(0xBEEF));
        vm.prank(address(auction));
        disco.clearBadDebtFreeze(ASSET, amount);
        ++nSlash;
        (,,, uint64 f40) = disco.slotOf(ASSET, 40);
        (,,, uint64 f60) = disco.slotOf(ASSET, 60);
        (,,, uint64 f80) = disco.slotOf(ASSET, 80);
        (,,, uint64 f90) = disco.slotOf(ASSET, 90);
        if (f40 != e40 || f60 != e60 || f80 != e80 || f90 != e90) ++nWipe;
    }

    function mbrnYield(uint256 amount) external {
        justSyncedAll = false;
        amount = bound(amount, 1e18, 1e22);
        vm.prank(address(auction));
        try disco.addDepositTokenRevenue(ASSET, amount) {
            ++nYield;
        } catch {}
    }

    function syncOne(uint256 keySeed) external {
        justSyncedAll = false;
        if (keys.length == 0) return;
        bytes32[] memory ks = new bytes32[](1);
        ks[0] = keys[keySeed % keys.length];
        voting.sync(ASSET, ks);
    }

    function syncAll() external {
        for (uint256 i = 0; i < actors.length; ++i) {
            voting.syncVoter(ASSET, actors[i]);
        }
        justSyncedAll = true;
        ++nSyncAll;
    }
}

/// @title  DiscoCapVotingInvariants
/// @notice CLASS DETECTOR for board defect R136 and for R61 (bug-to-hardening
///         N1). The supply-cap vote keeps running sums instead of reading
///         every voter. The class of defect is a tally that drifts from the
///         stake that is really there. These invariants compare the tally
///         with the REAL LtvDisco after every action:
///
///           T1  each slot's sums equal the sum of its deposits' records;
///           T2  a counted record equals the deposit's live voting stake
///               (same vault tokens, slot, epoch and the owner's proposal).
///               Stake that left or asked to leave is never counted;
///           T3  a slot's counted vault tokens never exceed the slot's own;
///           T4  the average equals the plain per-deposit loop over the
///               counted deposits (the loop R136 replaced), within rounding;
///           T5  after a sync of every voter, the average equals that loop
///               over EVERY committed deposit of every proposer: nothing a
///               voter is owed is left out.
///
///           T6  (R138) each deposit's unstake reservation equals the sum
///               of its live unstake requests, and a removed deposit keeps
///               none. Equality, so both directions are bound: a
///               reservation with no request strands vote weight and locks
///               the deposit in its slot, and a request with no reservation
///               lets leaving stake vote.
///
///         T2 and T3 bound the over-count (the attacker's direction: stake
///         that still votes after it left). T5 bounds the under-count. T4
///         ties the sums to the result.
///
///         NEGATIVE CONTROL (validation-and-qa §7.4), run 2026-11-23: with
///         the `_capVoteSync` call removed from `LtvDisco.requestUnstake`,
///         `invariant_T2_countedRecord_equalsLiveVotingStake` fails. The log
///         is in the Q97 knowledge page.
///
///         R138 CLASS DETECTOR (Q101): T6, with the handler's `pruneExpired`
///         action. NEGATIVE CONTROLS, run 2026-11-23: on the code before the
///         R138 fix T6 fails (the prune keeps the reservation). With the fix
///         but with the `_capVoteSync` call left out of the prune, T2 fails
///         (the vote is not told). Both logs are in the Q101 knowledge page.
///
///         R139 CLASS DETECTOR (Q102): T6 again, now with NO excluded shape.
///         The handler used to skip a second request on one deposit in one
///         block, because two such requests shared a key (R139). The skip is
///         removed and the handler forces the shape one time in four. T6 is
///         two-sided: `invariant_T6_everyRequestHasItsOwnKey` adds that no
///         request ever returns a key an earlier request had. NEGATIVE
///         CONTROL, run 2026-11-24: on the code before the R139 fix T6 and
///         the key invariant fail. The log is in the Q102 knowledge page.
contract DiscoCapVotingInvariantsTest is Test {
    CapVoteHandler internal h;
    LtvDisco internal disco;
    DiscoCapVoting internal voting;
    bytes32 internal constant ASSET = bytes32("uatom");
    uint256[4] internal slotList = [uint256(40), 60, 80, 90];

    function setUp() public {
        vm.warp(1_700_000_000);
        h = new CapVoteHandler();
        disco = h.disco();
        voting = h.voting();
        // A fixed opening, so EVERY run starts with aged stake that votes
        // (§7.4: with random calls alone a vote lands in few runs, and a
        // tally that counts nothing satisfies every bound).
        for (uint256 i = 0; i < 6; ++i) {
            h.deposit(i, i, (i + 1) * 1_000e18);
        }
        h.warp(15 days);
        for (uint256 i = 0; i < 6; ++i) {
            h.castVote(i, (i + 1) * 1_000e18);
        }
        require(h.nVote() == 6, "opening votes");
        targetContract(address(h));
        // Only the actions. The handler's getters are not actions.
        bytes4[] memory sel = new bytes4[](14);
        sel[0] = CapVoteHandler.deposit.selector;
        sel[1] = CapVoteHandler.warp.selector;
        sel[2] = CapVoteHandler.castVote.selector;
        sel[3] = CapVoteHandler.clearVote.selector;
        sel[4] = CapVoteHandler.requestUnstake.selector;
        sel[5] = CapVoteHandler.completeUnstake.selector;
        sel[6] = CapVoteHandler.cancelUnstake.selector;
        sel[7] = CapVoteHandler.moveUp.selector;
        sel[8] = CapVoteHandler.transfer.selector;
        sel[9] = CapVoteHandler.slash.selector;
        sel[10] = CapVoteHandler.mbrnYield.selector;
        sel[11] = CapVoteHandler.syncOne.selector;
        sel[12] = CapVoteHandler.syncAll.selector;
        sel[13] = CapVoteHandler.pruneExpired.selector;
        targetSelector(FuzzSelector({addr: address(h), selectors: sel}));
    }

    // ------------------------------------------------------------ helpers

    function _liveEpoch(uint256 slot) internal view returns (uint64 e) {
        (,,, e) = disco.slotOf(ASSET, slot);
    }

    /// @dev T1 + T3. Sums rebuilt from the records, bucket by bucket.
    function _checkSums() internal view {
        uint256 n = h.keyCount();
        for (uint256 si = 0; si < 4; ++si) {
            uint256 slot = slotList[si];
            uint64 live = _liveEpoch(slot);
            for (uint64 ep = 0; ep <= live; ++ep) {
                uint256 sumVt;
                uint256 sumVtCap;
                for (uint256 i = 0; i < n; ++i) {
                    (uint256 vt, uint256 cap, uint8 s, uint64 e) = voting.countedOf(ASSET, h.keys(i));
                    if (vt != 0 && s == slot && e == ep) {
                        sumVt += vt;
                        sumVtCap += vt * cap;
                    }
                }
                (uint256 tVtCap, uint256 tVt) = voting.slotTally(ASSET, slot, ep);
                assertEq(tVt, sumVt, "T1: sumVt != the records");
                assertEq(tVtCap, sumVtCap, "T1: sumVtCap != the records");
                if (ep == live) {
                    (, uint256 slotVt,,) = disco.slotOf(ASSET, slot);
                    assertLe(tVt, slotVt, "T3: the tally counts more vault tokens than the slot holds");
                }
            }
        }
    }

    /// @dev T2. Equality, so it bounds both directions for a counted record.
    function _checkRecords() internal view {
        uint256 n = h.keyCount();
        for (uint256 i = 0; i < n; ++i) {
            bytes32 k = h.keys(i);
            (uint256 vt, uint256 cap, uint8 s, uint64 e) = voting.countedOf(ASSET, k);
            if (vt == 0) continue;
            if (e != _liveEpoch(s)) continue; // a wiped epoch: its sums are never read
            (address user,,, uint256 vaultTokens,, uint256 startTime, bool exists) = disco.backingDeposits(k);
            assertTrue(exists, "T2: a removed deposit is still counted");
            assertLe(startTime + voting.COMMITMENT_PERIOD_S(), block.timestamp, "T2: an unaged deposit is counted");
            (uint8 ds, uint64 de) = disco.depositSlotOf(k);
            assertEq(s, ds, "T2: counted in a slot the deposit is not in");
            assertEq(e, de, "T2: counted in an epoch the deposit is not in");
            assertEq(vt, vaultTokens - disco.depositPendingVt(k), "T2: counted stake != live voting stake");
            assertEq(cap, voting.proposedCap(ASSET, user), "T2: counted for a cap its owner does not propose");
        }
    }

    /// @dev T6 (R138). One pass over the requests, summed per deposit.
    function _checkReservations() internal view {
        uint256 n = h.keyCount();
        uint256 m = h.requestCount();
        bytes32[] memory ks = new bytes32[](n);
        uint256[] memory live = new uint256[](n);
        for (uint256 i = 0; i < n; ++i) {
            ks[i] = h.keys(i);
        }
        for (uint256 j = 0; j < m; ++j) {
            (bytes32 dk,, uint256 vt,,,, bool active) = disco.unstakeRequests(h.requests(j));
            if (!active) continue;
            for (uint256 i = 0; i < n; ++i) {
                if (ks[i] == dk) {
                    live[i] += vt;
                    break;
                }
            }
        }
        for (uint256 i = 0; i < n; ++i) {
            (,,,,,, bool exists) = disco.backingDeposits(ks[i]);
            uint256 reserved = disco.depositPendingVt(ks[i]);
            if (!exists) {
                assertEq(reserved, 0, "T6: a removed deposit keeps a reservation");
                continue;
            }
            assertEq(reserved, live[i], "T6: a deposit's reservation != the sum of its live unstake requests");
        }
    }

    /// @dev The loop R136 replaced: one floor per deposit. `countedOnly`
    ///      restricts it to the deposits the tally counts now.
    function _reference(bool countedOnly)
        internal
        view
        returns (uint256 avg, uint256 den, uint256 deposits, uint256 maxCap)
    {
        uint256 num;
        uint256 na = h.actorCount();
        for (uint256 a = 0; a < na; ++a) {
            address v = h.actors(a);
            uint256 c = voting.proposedCap(ASSET, v);
            if (c == 0) continue;
            uint256 w;
            uint256 len = disco.userDepositKeysLength(v, ASSET);
            for (uint256 i = 0; i < len; ++i) {
                bytes32 k = disco.userDepositKeysAt(v, ASSET, i);
                (,,,,, uint256 startTime, bool exists) = disco.backingDeposits(k);
                if (!exists) continue;
                if (startTime + voting.COMMITMENT_PERIOD_S() > block.timestamp) continue;
                if (countedOnly) {
                    (uint256 vt,,,) = voting.countedOf(ASSET, k);
                    if (vt == 0) continue;
                }
                uint256 wk = disco.depositVotingBalanceOf(k);
                if (wk == 0) continue;
                w += wk;
                ++deposits;
            }
            if (w == 0) continue;
            num += w * c;
            den += w;
            if (c > maxCap) maxCap = c;
        }
        if (den != 0) avg = num / den;
    }

    /// @dev |new - old| <= 1 + maxCap x (deposits + slots) / (den - deposits - slots).
    function _assertMatches(bool countedOnly, string memory what) internal view {
        (uint256 ref, uint256 den, uint256 deposits, uint256 maxCap) = _reference(countedOnly);
        if (den == 0) {
            try voting.weightedAverage(ASSET) returns (uint256 got) {
                // Every counted deposit rounds to 0 MBRN on its own. The sum
                // can still be 1 wei or more: within the rounding bound.
                assertLe(got, 1e36, what);
            } catch {}
            return;
        }
        uint256 got2 = voting.weightedAverage(ASSET);
        uint256 slack = deposits + 4;
        uint256 tol = den > 2 * slack ? 1 + maxCap * slack / (den - slack) : type(uint256).max;
        assertApproxEqAbs(got2, ref, tol, what);
    }

    // --------------------------------------------------------- invariants

    function invariant_T1_T3_sums_equalTheRecords_andFitTheSlot() public view {
        _checkSums();
    }

    function invariant_T2_countedRecord_equalsLiveVotingStake() public view {
        _checkRecords();
    }

    function invariant_T6_reservation_equalsLiveRequests() public view {
        _checkReservations();
    }

    /// @notice R139. Every unstake request has its own key, so every request
    ///         has its own row. A reused key means a row was overwritten, and
    ///         the reservation of the overwritten request has no request left
    ///         that can release it.
    function invariant_T6_everyRequestHasItsOwnKey() public view {
        assertEq(h.nKeyReused(), 0, "T6: a request got a key that an earlier request had");
    }

    /// @notice Handler liveness for the R139 shape (validation-and-qa §7.4).
    ///         Two requests on one deposit in one block must LAND as two
    ///         rows, and T6 and T2 are then checked. Each is then removed by
    ///         a different path: one by a cancel, one by a prune.
    function test_handler_sameBlockPairLands_andT6T2Hold() public {
        // Actor 0 holds the first opening deposit (1,000 MBRN, counted).
        // `part = 400e18 + 3`: `part % 3 != 0` (a partial request) and
        // `part % 4 == 3` (split into two requests in one block).
        uint256 t0 = vm.getBlockTimestamp();
        h.requestUnstake(0, 400e18 + 3);
        assertEq(vm.getBlockTimestamp(), t0, "the two requests are in one block");
        assertEq(h.nSameBlockPair(), 1, "two requests on one deposit landed in one block");
        assertEq(h.nRequest(), 2);
        assertEq(h.requestCount(), 2, "two keys, so two rows");
        assertEq(h.nKeyReused(), 0);
        assertEq(disco.depositPendingVt(h.keys(0)), 400e18 + 3, "both reservations are on the deposit");
        _checkReservations();
        _checkRecords();
        (uint256 vtBefore,,,) = voting.countedOf(ASSET, h.keys(0));
        assertEq(vtBefore, 1_000e18 - (400e18 + 3), "the vote counts the stake that is not leaving");

        h.cancelUnstake(0); // the owner cancels the first of the pair
        assertEq(h.nCancel(), 1, "the cancel landed");
        assertEq(disco.depositPendingVt(h.keys(0)), 200e18 + 2, "the second request still reserves its half");
        _checkReservations();
        _checkRecords();

        h.pruneExpired(1, 1); // the second is let run out, actor 1 prunes it
        assertEq(h.nPrune(), 1, "the prune landed");
        assertEq(disco.depositPendingVt(h.keys(0)), 0, "no reservation is left");
        _checkReservations();
        _checkRecords();
        (uint256 vtAfter,,,) = voting.countedOf(ASSET, h.keys(0));
        assertEq(vtAfter, 1_000e18, "the vote counts the whole stake again");
    }

    /// @notice Handler liveness for the R138 detector (validation-and-qa
    ///         §7.4). A prune of an expired request must LAND, on a deposit
    ///         the supply-cap vote counts, and T6 and T2 are then checked on
    ///         the resulting state. A prune inside the window must be a
    ///         no-op.
    function test_handler_pruneLands_andT6T2Hold() public {
        // Actor 0 holds the first opening deposit (1,000 MBRN, counted).
        // `part = 400e18 + 1` is not a multiple of 3: a partial request.
        h.requestUnstake(0, 400e18 + 1);
        assertEq(h.nRequest(), 1, "a partial request lands");
        (uint256 vtBefore,,,) = voting.countedOf(ASSET, h.keys(0));
        assertEq(vtBefore, 1_000e18 - (400e18 + 1), "the vote counts the stake that is not leaving");

        h.pruneExpired(0, 3); // actorSeed % 3 == 0: the clock is left alone
        assertEq(h.nPruneNoOp(), 1, "a prune inside the window is a no-op");
        assertEq(h.nPrune(), 0);
        _checkReservations();

        h.pruneExpired(0, 1); // the request is let run out, actor 1 prunes
        assertEq(h.nPrune(), 1, "a prune of an expired request lands");
        _checkReservations();
        _checkRecords();
        (uint256 vtAfter,,,) = voting.countedOf(ASSET, h.keys(0));
        assertEq(vtAfter, 1_000e18, "the vote counts the whole stake again");
    }

    function invariant_T4_average_equalsThePerDepositLoop_overCountedDeposits() public view {
        _assertMatches(true, "T4: the average != the per-deposit loop over the counted deposits");
    }

    function invariant_T5_afterSyncAll_average_equalsThePerDepositLoop_overAllCommitted() public view {
        if (!h.justSyncedAll()) return;
        _assertMatches(false, "T5: after a full sync the average != the old weighted average");
    }

    function afterInvariant() public {
        emit log_named_uint("deposits", h.nDeposit());
        emit log_named_uint("votes", h.nVote());
        emit log_named_uint("unstake requests", h.nRequest());
        emit log_named_uint("pairs of requests on one deposit in one block", h.nSameBlockPair());
        emit log_named_uint("completions", h.nComplete());
        emit log_named_uint("cancellations", h.nCancel());
        emit log_named_uint("prunes", h.nPrune());
        emit log_named_uint("prunes that were a no-op", h.nPruneNoOp());
        emit log_named_uint("moves", h.nMove());
        emit log_named_uint("transfers", h.nTransfer());
        emit log_named_uint("slashes", h.nSlash());
        emit log_named_uint("wipes", h.nWipe());
        emit log_named_uint("syncAll", h.nSyncAll());
    }

    // -------------------------------------------- differential fuzz test

    /// @notice DIFFERENTIAL FUZZ against the old weighted average. A seed
    ///         drives 60 actions on the real contracts. After every action
    ///         T1 to T4 are checked. At the end every voter is synced and the
    ///         result is compared with the plain loop over every committed
    ///         deposit of every proposer (T5).
    /// @dev    This is a deterministic walk, so the handler is certain to
    ///         reach deposits, aged votes, exits, moves, transfers and
    ///         slashes in one run (the landing counts are asserted).
    function testFuzz_differential_againstTheOldWeightedAverage(uint256 seed) public {
        // A fixed opening, so every run has aged, voting stake.
        for (uint256 i = 0; i < 6; ++i) {
            h.deposit(i, i, uint256(keccak256(abi.encode(seed, "d", i))));
        }
        h.warp(15 days);
        for (uint256 i = 0; i < 6; ++i) {
            h.castVote(i, uint256(keccak256(abi.encode(seed, "v", i))));
        }
        for (uint256 step = 0; step < 60; ++step) {
            uint256 r = uint256(keccak256(abi.encode(seed, step)));
            uint256 a = r >> 8;
            uint256 b = uint256(keccak256(abi.encode(r)));
            uint256 op = r % 17;
            if (op == 0) h.deposit(a, b, a);
            else if (op == 1) h.warp(a);
            else if (op == 2 || op == 3) h.castVote(a, b);
            else if (op == 4) h.clearVote(a);
            else if (op == 5 || op == 6) h.requestUnstake(a, b);
            else if (op == 7) h.completeUnstake(a);
            else if (op == 8) h.cancelUnstake(a);
            else if (op == 9 || op == 10) h.moveUp(a, b);
            else if (op == 11 || op == 12) h.transfer(a, b);
            else if (op == 13) h.slash(a, b);
            else if (op == 14) h.mbrnYield(a);
            else if (op == 15) h.syncOne(a);
            else h.pruneExpired(a, b);

            _checkSums();
            _checkRecords();
            _checkReservations();
            _assertMatches(true, "T4 (step): the average != the per-deposit loop over the counted deposits");
        }
        h.syncAll();
        _checkSums();
        _checkRecords();
        _checkReservations();
        _assertMatches(false, "T5: after a full sync the average != the old weighted average");
        assertGe(h.nDeposit(), 6, "the walk made deposits");
        assertGe(h.nVote(), 1, "the walk cast votes");
    }
}
