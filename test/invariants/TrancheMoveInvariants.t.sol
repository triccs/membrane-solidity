// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Transmuter} from "../../contracts/Transmuter.sol";
import {MembraneToken} from "../../contracts/lib/Tokenfactory.sol";
import {ICollateral} from "../../contracts/interfaces/IPhaseD.sol";

/// @notice Collateral stub for the R40 invariant run: every asset valid, no
///         onboarding lock.
contract MoveCollateral is ICollateral {
    function requireWithdrawAllowed(bytes32 a) external pure {
        require(a != bytes32(type(uint256).max), "not registered"); // GLOBAL_SENIOR_KEY
    }
    function requireBorrowAllowed(bytes32, uint256, uint256, uint256) external pure {}

    function currentMaxLTV(bytes32) external pure returns (uint256) {
        return 0;
    }

    function isAssetInOnboarding(bytes32) external pure returns (bool) {
        return false;
    }

    function isValidCollateral(bytes32 a) external pure returns (bool) {
        return a != bytes32(type(uint256).max); // production refuses GLOBAL_SENIOR_KEY
    }
}

/// @notice Handler for the R40 invariants. Drives every writer of tranche
///         state — deposits, senior exits, junior exits through intents,
///         delayed tranche moves (request / execute / cancel), revenue,
///         partial AND full losses (wipes), share transfers and time — and
///         records ghost violations for the properties checked at the moment
///         they can break:
///           I1  a move never lowers another holder's claim, nor raises it
///               by more than rounding dust;
///           I2  no mint succeeds into a wiped tranche (price < 1e-9,
///               including T == 0), and a deposit never raises other
///               holders' claims by more than dust;
///           I3  a move applies only at or after request + switching_period.
///           pot pooled orphan revenue (review F1/F1b) leaves the swap-fee pot
///               only into tranches that have holders, conserved to the wei.
contract TrancheMoveHandler is Test {
    Transmuter internal tr;
    MembraneToken internal cdt;
    address internal cdp;
    address internal revdist;
    uint64 internal period;

    address[] public actors;
    bytes32[4] internal assets;
    bool[4] internal juniors;

    struct Pending {
        uint256 id;
        address user;
        uint256 requestedAt;
        bool live;
    }

    Pending[] internal pending;

    // Ghost violation flags + coverage counters.
    bool public gI1;
    bool public gI2;
    bool public gI3;
    bool public gPot;
    string public why;
    uint256 public movesApplied;
    uint256 public wipes;
    uint256 public mintsRefusedWiped;
    uint256 public depositsChecked;
    uint256 public revenuePooledEmpty;
    uint256 public potDistributions;

    constructor(Transmuter tr_, MembraneToken cdt_, address cdp_, address revdist_, uint64 period_) {
        tr = tr_;
        cdt = cdt_;
        cdp = cdp_;
        revdist = revdist_;
        period = period_;
        actors.push(address(0xA1));
        actors.push(address(0xA2));
        actors.push(address(0xA3));
        assets = [bytes32("eth"), bytes32("eth"), bytes32("btc"), bytes32("btc")];
        juniors = [true, false, true, false];
    }

    function actorCount() external view returns (uint256) {
        return actors.length;
    }

    function trancheAt(uint256 k) external view returns (bytes32, bool) {
        return (assets[k], juniors[k]);
    }

    // ---------------------------------------------------------------
    // views
    // ---------------------------------------------------------------

    function _claim(address u, uint256 k) internal view returns (uint256 v) {
        (, v,) = tr.previewSettledBalance(u, assets[k], juniors[k]);
    }

    function _snapshot() internal view returns (uint256[12] memory c) {
        for (uint256 u = 0; u < 3; u++) {
            for (uint256 k = 0; k < 4; k++) {
                c[u * 4 + k] = _claim(actors[u], k);
            }
        }
    }

    /// @dev Rounding dust bound for tranche k: one share's value (ceil) + 2.
    function _dust(uint256 k) internal view returns (uint256) {
        (uint256 s, uint256 t) = tr.trancheStates(assets[k], juniors[k]);
        return s == 0 ? 2 : (t + s - 1) / s + 2;
    }

    function _wiped(uint256 k) internal view returns (bool) {
        (uint256 s, uint256 t) = tr.trancheStates(assets[k], juniors[k]);
        return s != 0 && t * 1e9 < s;
    }

    function _flag(uint8 which, string memory reason) internal {
        if (which == 1) gI1 = true;
        if (which == 2) gI2 = true;
        if (which == 3) gI3 = true;
        if (which == 4) gPot = true;
        why = reason;
    }

    // ---------------------------------------------------------------
    // actions
    // ---------------------------------------------------------------

    function deposit(uint256 actorSeed, uint256 kSeed, uint256 amount) external {
        address u = actors[actorSeed % 3];
        uint256 k = kSeed % 4;
        amount = bound(amount, 1, 100_000e18);
        bool wasWiped = _wiped(k);
        uint256[12] memory pre = _snapshot();
        uint256 dust = _dust(k);
        bytes32[] memory a = new bytes32[](1);
        bool[] memory j = new bool[](1);
        uint256[] memory v = new uint256[](1);
        a[0] = assets[k];
        j[0] = juniors[k];
        v[0] = amount;
        vm.startPrank(u);
        cdt.approve(address(tr), amount);
        try tr.enterVault(u, amount, 0, a, j, v, bytes32(0)) {
            vm.stopPrank();
            depositsChecked++;
            if (wasWiped) _flag(2, "I2: deposit minted into a wiped tranche");
            // Attacker direction: other holders want their claims UP from
            // someone else's deposit (zombie capture). Bound it to dust.
            for (uint256 x = 0; x < 3; x++) {
                if (actors[x] == u) continue;
                uint256 after_ = _claim(actors[x], k);
                if (after_ > pre[x * 4 + k] + dust) _flag(2, "I2: another holder captured deposit value");
            }
        } catch {
            vm.stopPrank();
            if (wasWiped) mintsRefusedWiped++;
        }
    }

    function exitSenior(uint256 actorSeed, uint256 assetSeed, uint256 frac) external {
        address u = actors[actorSeed % 3];
        uint256 k = (assetSeed % 2) * 2 + 1; // senior slots 1, 3
        uint256 bal = tr.userTranches(u, assets[k], false);
        if (bal == 0) return;
        uint256 vt = bound(frac, 1, bal);
        bytes32[] memory a = new bytes32[](1);
        bool[] memory j = new bool[](1);
        uint256[] memory v = new uint256[](1);
        a[0] = assets[k];
        v[0] = vt;
        vm.prank(u);
        try tr.exitVault(u, u, a, j, v, Transmuter.WithdrawAs.CDT) {} catch {}
    }

    function exitJunior(uint256 actorSeed, uint256 assetSeed, uint256 frac) external {
        address u = actors[actorSeed % 3];
        uint256 k = (assetSeed % 2) * 2; // junior slots 0, 2
        uint256 bal = tr.userTranches(u, assets[k], true);
        if (bal == 0) return;
        uint256 vt = bound(frac, 1, bal);
        vm.prank(u);
        uint256 id = tr.requestSwitch(Transmuter.IntentKind.JuniorExit, abi.encode(assets[k], vt, u));
        vm.warp(vm.getBlockTimestamp() + period);
        tr.executeSwitch(id);
        bytes32[] memory a = new bytes32[](1);
        bool[] memory j = new bool[](1);
        uint256[] memory v = new uint256[](1);
        a[0] = assets[k];
        j[0] = true;
        v[0] = vt;
        vm.prank(u);
        try tr.exitVault(u, u, a, j, v, Transmuter.WithdrawAs.CDT) {} catch {}
    }

    function requestMove(uint256 actorSeed, uint256 fromSeed, uint256 toSeed, uint256 frac) external {
        address u = actors[actorSeed % 3];
        uint256 f = fromSeed % 4;
        uint256 t = toSeed % 4;
        if (f == t) return;
        uint256 bal = tr.userTranches(u, assets[f], juniors[f]);
        if (bal == 0) return;
        uint256 vt = bound(frac, 1, bal);
        vm.prank(u);
        uint256 id = tr.requestTrancheUpdate(assets[f], juniors[f], assets[t], juniors[t], vt);
        pending.push(Pending(id, u, vm.getBlockTimestamp(), true));
    }

    function executeMove(uint256 idxSeed, uint256 waitSeed) external {
        if (pending.length == 0) return;
        Pending storage p = pending[idxSeed % pending.length];
        if (!p.live) return;
        // Sometimes try early (must fail), usually at/after unlock.
        uint256 target = p.requestedAt + bound(waitSeed, 0, period + 3 days);
        if (target > vm.getBlockTimestamp()) vm.warp(target);
        uint256[12] memory pre = _snapshot();
        uint256[4] memory dust;
        for (uint256 k = 0; k < 4; k++) {
            dust[k] = _dust(k);
        }
        uint256 maxDust;
        for (uint256 k = 0; k < 4; k++) {
            if (dust[k] > maxDust) maxDust = dust[k];
        }
        (bool wasWipedAny) = _anyWiped();
        vm.prank(p.user);
        try tr.executeSwitch(p.id) {
            p.live = false;
            movesApplied++;
            if (vm.getBlockTimestamp() < p.requestedAt + period) _flag(3, "I3: move applied before the period");
            // I1: every OTHER holder's claim, on every tranche: before <= after
            // <= before + dust. Attacker (mover) direction: theirs DOWN.
            for (uint256 x = 0; x < 3; x++) {
                if (actors[x] == p.user) continue;
                for (uint256 k = 0; k < 4; k++) {
                    uint256 a = _claim(actors[x], k);
                    uint256 b = pre[x * 4 + k];
                    if (a < b) _flag(1, "I1: a move lowered another holder's claim");
                    if (a > b + dust[k]) _flag(1, "I1: a move gifted another holder more than dust");
                }
            }
            // The mover never gains (attacker direction: their value UP).
            uint256 mb;
            uint256 ma;
            for (uint256 k = 0; k < 4; k++) {
                mb += pre[_ix(p.user) * 4 + k];
                ma += _claim(p.user, k);
            }
            if (ma > mb + 1) _flag(1, "I1: mover gained value");
            if (ma + 2 * maxDust < mb) _flag(1, "I1: mover lost more than dust");
            wasWipedAny; // (a move into a wiped target must have reverted)
        } catch {
            // Early, expired, wiped target, zero value, or balance gone.
        }
    }

    function cancelMove(uint256 idxSeed) external {
        if (pending.length == 0) return;
        Pending storage p = pending[idxSeed % pending.length];
        if (!p.live) return;
        vm.prank(p.user);
        try tr.cancelSwitch(p.id) {
            p.live = false;
        } catch {}
    }

    /// @dev Revenue is attempted on EVERY tranche, empty ones included: yield
    ///      into a share-less tranche must go to the swap-fee pot (review
    ///      F1/F1b). Booked there, the next mint or move would capture it as
    ///      orphan stake; reverted, RevDist would hold it for whoever arrives
    ///      first.
    function revenue(uint256 kSeed, uint256 amount) external {
        uint256 k = kSeed % 4;
        (uint256 s,) = tr.trancheStates(assets[k], juniors[k]);
        amount = bound(amount, 1, 50_000e18);
        uint256 pot = tr.undistributedFees();
        vm.startPrank(revdist);
        cdt.approve(address(tr), amount);
        try tr.addRevenue(assets[k], juniors[k], amount) {
            if (s == 0) {
                (, uint256 t) = tr.trancheStates(assets[k], juniors[k]);
                if (t != 0) _flag(2, "F1: yield booked on a share-less tranche");
                if (tr.undistributedFees() != pot + amount) _flag(2, "F1b: empty-tranche yield not pooled");
                revenuePooledEmpty++;
            }
        } catch {
            _flag(2, "F1b: revenue reverted (RevDist would hold it for the first holder)");
        }
        vm.stopPrank();
    }

    /// @dev Permissionless `distributeSwapFees` over every tranche (full
    ///      coverage), in a rotated order so any tranche can be the
    ///      remainder-taker. Attacker direction: pot value lands on a
    ///      share-less tranche (orphan stake again), is created or destroyed,
    ///      or a holder's claim FALLS.
    function distributePot(uint256 rotSeed) external {
        uint256 pot = tr.undistributedFees();
        if (pot == 0) return;
        uint256 r = rotSeed % 4;
        bytes32[] memory a = new bytes32[](4);
        bool[] memory j = new bool[](4);
        uint256 sumTBefore;
        bool[4] memory shareless;
        for (uint256 i = 0; i < 4; i++) {
            uint256 k = (r + i) % 4;
            a[i] = assets[k];
            j[i] = juniors[k];
            (uint256 s, uint256 t) = tr.trancheStates(assets[k], juniors[k]);
            sumTBefore += t;
            shareless[k] = s == 0;
        }
        uint256[12] memory pre = _snapshot();
        try tr.distributeSwapFees(a, j) {
            potDistributions++;
        } catch {
            _flag(4, "pot: distributeSwapFees reverted on a full-coverage list");
            return;
        }
        uint256 sumTAfter;
        for (uint256 k = 0; k < 4; k++) {
            (uint256 s, uint256 t) = tr.trancheStates(assets[k], juniors[k]);
            sumTAfter += t;
            if (shareless[k] && t != 0) _flag(4, "pot: a share-less tranche took pool value");
            if (s == 0 && t != 0) _flag(4, "pot: orphan stake after distribution");
        }
        uint256 handed = pot - tr.undistributedFees();
        if (sumTAfter != sumTBefore + handed) _flag(4, "pot: value created or destroyed");
        uint256[12] memory post = _snapshot();
        for (uint256 i = 0; i < 12; i++) {
            if (post[i] < pre[i]) _flag(4, "pot: a holder's claim fell");
        }
    }

    /// @dev Partial OR full loss. `fracBps >= 10_000` wipes the tranche.
    function loss(uint256 kSeed, uint256 fracBps) external {
        uint256 k = kSeed % 4;
        (, uint256 t) = tr.trancheStates(assets[k], juniors[k]);
        if (t == 0) return;
        fracBps = bound(fracBps, 1, 12_000);
        uint256 amt = (t * fracBps) / 10_000;
        if (amt == 0) return;
        vm.prank(cdp);
        if (juniors[k]) tr.absorbFromJunior(assets[k], amt);
        else tr.absorbFromSenior(assets[k], amt);
        if (amt >= t) wipes++;
    }

    function transfer(uint256 fromSeed, uint256 toSeed, uint256 kSeed, uint256 frac) external {
        address from = actors[fromSeed % 3];
        address to = actors[toSeed % 3];
        if (from == to) return;
        uint256 k = kSeed % 4;
        uint256 bal = tr.userTranches(from, assets[k], juniors[k]);
        if (bal == 0) return;
        uint256 vt = bound(frac, 1, bal);
        vm.prank(from);
        try tr.transferDepositOwnership(from, to, assets[k], juniors[k], vt) {} catch {}
    }

    function warp(uint256 dt) external {
        vm.warp(vm.getBlockTimestamp() + bound(dt, 1, 5 days));
    }

    function _ix(address u) internal view returns (uint256) {
        for (uint256 i = 0; i < 3; i++) {
            if (actors[i] == u) return i;
        }
        revert("actor");
    }

    function _anyWiped() internal view returns (bool w) {
        for (uint256 k = 0; k < 4; k++) {
            if (_wiped(k)) w = true;
        }
    }
}

/// @title  R40 invariants (I1, I2, I3) + share/stake conservation.
contract TrancheMoveInvariants is Test {
    Transmuter internal tr;
    MembraneToken internal cdt;
    TrancheMoveHandler internal h;

    address internal constant OWNER = address(0xA11CE);
    address internal constant CDP = address(0xCDD);
    address internal constant REVDIST = address(0xDDD);
    uint64 internal constant PERIOD = 7 days;

    function setUp() public {
        vm.warp(10 days);
        cdt = new MembraneToken("CDT", "CDT", OWNER);
        MembraneToken paired = new MembraneToken("USDC", "USDC", OWNER);
        MoveCollateral coll = new MoveCollateral();
        Transmuter.TConfig memory cfg = Transmuter.TConfig({
            discounts_contract: address(0),
            cdp_contract: CDP,
            collateral_contract: address(coll),
            acquisition_contract: address(0),
            revenue_distributor: REVDIST,
            cdt_denom: bytes32("CDT"),
            paired_asset_denom: bytes32("USDC"),
            usage_fee: 1e16,
            affiliate_fee: 0,
            send_swap_fee: false,
            revenue_distributor_fee_percentage: 1e17,
            max_management_fee: 1e17,
            switching_period: PERIOD,
            switching_execution_window: 2 days
        });
        tr = new Transmuter(OWNER, address(0xB0B), cfg, IERC20(address(cdt)), IERC20(address(paired)));
        h = new TrancheMoveHandler(tr, cdt, CDP, REVDIST, PERIOD);
        vm.startPrank(OWNER);
        cdt.grantRole(cdt.MINTER_ROLE(), OWNER);
        for (uint256 i = 0; i < h.actorCount(); i++) {
            cdt.mint(h.actors(i), 1e30);
        }
        cdt.mint(REVDIST, 1e30);
        vm.stopPrank();

        targetContract(address(h));
    }

    /// forge-config: default.invariant.runs = 512
    /// forge-config: default.invariant.depth = 64
    function invariant_potGoesOnlyToHolders() public view {
        assertFalse(h.gPot(), h.why());
    }

    /// forge-config: default.invariant.runs = 512
    /// forge-config: default.invariant.depth = 64
    function invariant_I1_movesAreValueNeutral() public view {
        assertFalse(h.gI1(), h.why());
    }

    /// forge-config: default.invariant.runs = 512
    /// forge-config: default.invariant.depth = 64
    function invariant_I2_noZombieClaims() public view {
        assertFalse(h.gI2(), h.why());
    }

    /// forge-config: default.invariant.runs = 512
    /// forge-config: default.invariant.depth = 64
    function invariant_I3_everyMoveWaitsThePeriod() public view {
        assertFalse(h.gI3(), h.why());
    }

    /// @notice Shares: per tranche, the holders' balances sum to the supply
    ///         and a share-less tranche holds no stake (review F1).
    ///         exactly (a move or mint cannot create unbacked shares).
    ///         Stake: per tranche, the holders' claims never exceed T
    ///         (attacker direction: claims UP = insolvency) and fall short of
    ///         it by at most rounding dust when shares exist (value never
    ///         vanishes into an unclaimable remainder). Sum T ==
    ///         totalTrancheStaked, and the CDT on hand backs it.
    /// forge-config: default.invariant.runs = 512
    /// forge-config: default.invariant.depth = 64
    function invariant_sharesAndStakeConserved() public view {
        uint256 sumT;
        uint256 n = h.actorCount();
        for (uint256 k = 0; k < 4; k++) {
            (bytes32 a, bool j) = h.trancheAt(k);
            (uint256 s, uint256 t) = tr.trancheStates(a, j);
            uint256 sumVt;
            uint256 sumClaims;
            for (uint256 i = 0; i < n; i++) {
                address u = h.actors(i);
                sumVt += tr.userTranches(u, a, j);
                (, uint256 c,) = tr.previewSettledBalance(u, a, j);
                sumClaims += c;
            }
            assertEq(sumVt, s, "sum of holder shares == supply");
            // Review F1: no orphan stake. Attacker direction: T UP on a
            // share-less tranche, for the next mint or move to capture.
            if (s == 0) assertEq(t, 0, "orphan stake on a share-less tranche");
            assertLe(sumClaims, t, "claims exceed stake (insolvent)");
            if (s != 0) assertGe(sumClaims + n, t, "stake stranded beyond rounding dust");
            sumT += t;
        }
        assertEq(sumT, tr.totalTrancheStaked(), "sum T == totalTrancheStaked");
        assertGe(
            cdt.balanceOf(address(tr)),
            tr.totalTrancheStaked() + tr.undistributedFees(),
            "CDT backs the stake and the pooled orphan revenue"
        );
    }
}
