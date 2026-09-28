// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {StdStorage, stdStorage} from "forge-std/StdStorage.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Transmuter} from "../../contracts/Transmuter.sol";
import {Collateral} from "../../contracts/Collateral.sol";
import {MembraneToken} from "../../contracts/lib/Tokenfactory.sol";
import {MembraneConstants} from "../../contracts/lib/Constants.sol";

/// @notice Drives the global senior tranche (docs/GLOBAL-SENIOR-TRANCHE-DESIGN.md)
///         alongside explicit tranches on two real Collateral listings.
///         Per-event split bounds are checked INSIDE the handler (the only
///         place pre/post state of one absorb is visible) and latched into a
///         ghost flag the invariant reads.
contract GlobalSeniorHandler is Test {
    using stdStorage for StdStorage;

    Transmuter internal tr;
    MembraneToken internal cdt;
    address internal cdp;
    address internal revdist;
    bytes32 internal constant GS = MembraneConstants.GLOBAL_SENIOR_KEY;
    bytes32[2] internal assets = [bytes32("eth"), bytes32("btc")];
    address[3] internal actors = [address(0xA1), address(0xA2), address(0xA3)];

    // ghosts
    bool public splitViolated;
    string public splitWhy;
    uint256 public ghostHoleOpened; // Σ residual handed to haircut claims
    uint256 public ghostRefilled; // Σ consumed by refillLargestFirst
    uint256 public ghostClaimed; // Σ paid by claimRefill
    uint256 public ghostFeesAccrued; // Σ swap fees put into the pot
    uint256 public ghostFeesCredited; // Σ stake credited by distributeSwapFees
    // TRUE senior balance of each actor when each haircut epoch opened, and
    // each epoch's initial residual (memo §12.4 class detector).
    mapping(bytes32 => mapping(uint256 => mapping(address => uint256))) public trueShare;
    mapping(bytes32 => mapping(uint256 => uint256)) public initialHole;

    constructor(Transmuter tr_, MembraneToken cdt_, address cdp_, address revdist_) {
        tr = tr_;
        cdt = cdt_;
        cdp = cdp_;
        revdist = revdist_;
    }

    function _staked(bytes32 a, bool j) internal view returns (uint256 s) {
        (, s) = tr.trancheStates(a, j);
    }

    function _one(bytes32 a, bool j, uint256 v)
        internal
        pure
        returns (bytes32[] memory aa, bool[] memory jj, uint256[] memory vv)
    {
        aa = new bytes32[](1);
        jj = new bool[](1);
        vv = new uint256[](1);
        aa[0] = a;
        jj[0] = j;
        vv[0] = v;
    }

    function gsDeposit(uint256 who, uint256 amt) external {
        amt = bound(amt, 1e6, 100_000e18);
        address u = actors[who % 3];
        vm.startPrank(u);
        cdt.approve(address(tr), amt);
        try tr.enterVault(u, amt, 0, new bytes32[](0), new bool[](0), new uint256[](0), bytes32(0)) {} catch {}
        vm.stopPrank();
    }

    function trancheDeposit(uint256 who, uint256 ai, bool junior, uint256 amt) external {
        amt = bound(amt, 1e6, 100_000e18);
        address u = actors[who % 3];
        (bytes32[] memory a, bool[] memory j, uint256[] memory v) = _one(assets[ai % 2], junior, amt);
        vm.startPrank(u);
        cdt.approve(address(tr), amt);
        try tr.enterVault(u, amt, 0, a, j, v, bytes32(0)) {} catch {}
        vm.stopPrank();
    }

    function seniorExit(uint256 who, uint256 which, uint256 frac) external {
        address u = actors[who % 3];
        bytes32 key = which % 3 == 2 ? GS : assets[which % 3];
        uint256 bal = tr.userTranches(u, key, false);
        if (bal == 0) return;
        frac = bound(frac, 1, 150);
        // Biased toward FULL exits (frac > 100): a full exit resets the join
        // stamp, which is what the stamp-moves refill class needs to be reached.
        uint256 vt = frac > 100 ? bal : (bal * frac) / 100;
        if (vt == 0) return;
        (bytes32[] memory a, bool[] memory j, uint256[] memory v) = _one(key, false, vt);
        vm.prank(u);
        try tr.exitVault(u, u, a, j, v, Transmuter.WithdrawAs.CDT) {} catch {}
    }

    /// Full exit then immediate re-entry on the same senior key: the holder
    /// keeps its old at-haircut claims but gets a NEW join stamp — the state a
    /// stamp-gated snapshot mishandles in both directions (its own old epochs
    /// hidden; a later transfer from an older holder re-opening them).
    function rejoin(uint256 who, uint256 which, uint256 amt) external {
        address u = actors[who % 3];
        bytes32 key = which % 3 == 2 ? GS : assets[which % 3];
        uint256 bal = tr.userTranches(u, key, false);
        if (bal > 0) {
            (bytes32[] memory a, bool[] memory j, uint256[] memory v) = _one(key, false, bal);
            vm.prank(u);
            try tr.exitVault(u, u, a, j, v, Transmuter.WithdrawAs.CDT) {} catch {
                return;
            }
        }
        amt = bound(amt, 1e18, 100_000e18);
        vm.startPrank(u);
        cdt.approve(address(tr), amt);
        if (key == GS) {
            try tr.enterVault(u, amt, 0, new bytes32[](0), new bool[](0), new uint256[](0), bytes32(0)) {} catch {}
        } else {
            (bytes32[] memory a2, bool[] memory j2, uint256[] memory v2) = _one(key, false, amt);
            try tr.enterVault(u, amt, 0, a2, j2, v2, bytes32(0)) {} catch {}
        }
        vm.stopPrank();
    }

    function revenue(uint256 ai, bool junior, uint256 amt) external {
        amt = bound(amt, 1, 10_000e18);
        vm.prank(revdist);
        try tr.addRevenue(assets[ai % 2], junior, amt) {} catch {}
    }

    /// Absorb through either live entrypoint; check the split of THIS event.
    function absorb(uint256 ai, uint256 amt, bool viaAssign) external {
        bytes32 a = assets[ai % 2];
        amt = bound(amt, 1, 200_000e18);
        uint256 j0 = _staked(a, true);
        uint256 s0 = _staked(a, false);
        uint256 g0 = _staked(GS, false);
        uint256 e = tr.globalSeniorExposure(a);
        uint256 hole0 = tr.totalOutstandingHole();

        uint256 ep0 = tr.epochId(a);
        uint256 epG0 = tr.epochId(GS);
        // Keep every key inside one 64-epoch claim window so a claim settles
        // all of a holder's epochs (the equality check below relies on it).
        if (ep0 >= 50 || epG0 >= 50) return;
        uint256 layerAmt = amt;
        vm.prank(cdp);
        if (viaAssign) {
            tr.assignBadDebt(a, amt);
            layerAmt = amt - (j0 - _staked(a, true));
        } else {
            tr.absorbFromSenior(a, amt);
        }
        _recordEpochs(a, ep0);
        _recordEpochs(GS, epG0);
        uint256 gLoss = g0 - _staked(GS, false);
        uint256 sLoss = s0 - _staked(a, false);
        uint256 residual = tr.totalOutstandingHole() - hole0;
        ghostHoleOpened += residual;
        uint256 c = s0 + e;

        if (e > g0) _flag("exposure > G");
        if (gLoss + sLoss + residual != layerAmt) _flag("absorbed + residual != amount");
        if (gLoss > e) _flag("GS lost more than its exposure");
        if (layerAmt < c) {
            // Attacker = GS holder wants gLoss DOWN; explicit senior wants it
            // UP. Pro-rata ± 1 wei, both directions.
            if (gLoss * c > layerAmt * e) _flag("gLoss above pro-rata");
            if ((gLoss + 1) * c < layerAmt * e) _flag("gLoss below pro-rata - 1");
            if (residual != 0) _flag("residual before the layer is drained");
        } else if (gLoss != e || sLoss != s0) {
            _flag("layer not drained before a residual");
        }
    }

    function _recordEpochs(bytes32 key, uint256 before) internal {
        uint256 latest = tr.epochId(key);
        for (uint256 e = before + 1; e <= latest; ++e) {
            initialHole[key][e] = tr.outstandingClaim(e, key);
            for (uint256 k; k < 3; ++k) {
                trueShare[key][e][actors[k]] = tr.userTranches(actors[k], key, false);
            }
        }
    }

    /// Σ_e floor(consumed_e · trueShare_e / snapshotShares_e) — what `u` is
    /// owed on `key` so far if snapshots are the at-haircut balances.
    function owed(address u, bytes32 key) public view returns (uint256 tot) {
        uint256 latest = tr.epochId(key);
        for (uint256 e = 1; e <= latest; ++e) {
            uint256 sh = tr.snapshotShares(e, key);
            if (sh == 0) continue;
            uint256 consumed = initialHole[key][e] - tr.outstandingClaim(e, key);
            tot += (consumed * trueShare[key][e][u]) / sh;
        }
    }

    /// O-GS-1 surface: senior shares (GS or explicit) move between actors.
    function transfer(uint256 from, uint256 to, uint256 which, uint256 frac) external {
        address f = actors[from % 3];
        address t = actors[to % 3];
        if (f == t) return;
        bytes32 key = which % 3 == 2 ? GS : assets[which % 3];
        uint256 bal = tr.userTranches(f, key, false);
        if (bal == 0) return;
        uint256 vt = (bal * bound(frac, 1, 100)) / 100;
        if (vt == 0) return;
        vm.prank(f);
        try tr.transferDepositOwnership(f, t, key, false, vt) {} catch {
            _flag("senior transfer reverted"); // backlog impossible below 64 epochs
        }
    }

    /// O-GS-1 surface: repay from a senior position (GS or explicit).
    function repayFrom(uint256 who, uint256 which, uint256 frac) external {
        address u = actors[who % 3];
        bytes32 key = which % 3 == 2 ? GS : assets[which % 3];
        uint256 v = tr.userStakeCdt(u, key, false);
        uint256 amt = (v * bound(frac, 1, 90)) / 100;
        if (amt == 0) return;
        vm.prank(u);
        try tr.repayUserDebt(1, key, false, amt) {} catch {}
    }

    function materialize(uint256 who, uint256 which) external {
        bytes32 key = which % 3 == 2 ? GS : assets[which % 3];
        // Low-level so the harness also compiles against the pre-fix
        // contract (negative control); post-fix it must never revert.
        (bool ok,) = address(tr).call(
            abi.encodeWithSignature("materializeSeniorSnapshots(address,bytes32)", actors[who % 3], key)
        );
        ok;
    }

    /// Swap fees accrue, then a permissionless caller distributes with an
    /// arbitrary subset (possibly partial) of the five tranche keys.
    function fees(uint256 amt, uint256 mask) external {
        amt = bound(amt, 0, 1_000e18);
        if (amt > 0) {
            uint256 pot = tr.undistributedFees();
            stdstore.target(address(tr)).sig("undistributedFees()").checked_write(pot + amt);
            deal(address(cdt), address(tr), cdt.balanceOf(address(tr)) + amt);
            ghostFeesAccrued += amt;
        }
        bytes32[5] memory ka = [GS, assets[0], assets[0], assets[1], assets[1]];
        bool[5] memory kj = [false, false, true, false, true];
        mask = bound(mask, 1, 31);
        uint256 n;
        for (uint256 k; k < 5; ++k) if (mask & (1 << k) != 0) ++n;
        bytes32[] memory a = new bytes32[](n);
        bool[] memory j = new bool[](n);
        uint256[5] memory before;
        uint256 m;
        for (uint256 k; k < 5; ++k) {
            before[k] = _staked(ka[k], kj[k]);
            if (mask & (1 << k) != 0) {
                a[m] = ka[k];
                j[m++] = kj[k];
            }
        }
        uint256 undist = tr.undistributedFees();
        uint256 total = tr.totalTrancheStaked();
        try tr.distributeSwapFees(a, j) {
            uint256 credited;
            for (uint256 k; k < 5; ++k) {
                uint256 d = _staked(ka[k], kj[k]) - before[k];
                credited += d;
                if (undist == 0 || total == 0) continue;
                // Attacker = a listed tranche wanting its credit UP at an
                // omitted/other tranche's expense; victim wants it DOWN.
                // Each tranche: pro-rata floor, plus at most n wei of dust.
                uint256 fair = (undist * before[k]) / total;
                if (d < fair) _flag("tranche credited below its pro-rata share");
                if (d > fair + n) _flag("tranche credited above its pro-rata share");
            }
            ghostFeesCredited += credited;
        } catch {}
    }

    function refill(uint256 amt) external {
        amt = bound(amt, 0, 50_000e18);
        vm.startPrank(revdist);
        cdt.approve(address(tr), amt);
        try tr.refillLargestFirst(amt) returns (uint256 c) {
            ghostRefilled += c;
        } catch {}
        vm.stopPrank();
    }

    function claim(uint256 who, uint256 which) external {
        address u = actors[who % 3];
        bytes32 key = which % 3 == 2 ? GS : assets[which % 3];
        vm.prank(u);
        try tr.claimRefill(key) returns (uint256 p) {
            ghostClaimed += p;
            // Attacker = a claimant wanting its payout UP (e.g. shares moved
            // to it after a haircut); victim = a holder-of-record whose payout
            // goes DOWN. Equality to the at-haircut entitlement fails both.
            if (tr.claimRefilled(u, key) != owed(u, key)) _flag("refill paid != at-haircut entitlement");
        } catch {
            _flag("claimRefill reverted"); // escrow underflow = over-claim
        }
    }

    function tick(uint256 dt) external {
        vm.warp(block.timestamp + bound(dt, 1, 20 days));
    }

    function _flag(string memory why) internal {
        if (!splitViolated) {
            splitViolated = true;
            splitWhy = why;
        }
    }
}

contract GlobalSeniorInvariantsTest is Test {
    Transmuter internal tr;
    Collateral internal col;
    MembraneToken internal cdt;
    GlobalSeniorHandler internal handler;

    address internal constant OWNER = address(0xA11CE);
    address internal constant GOV = address(0xB0B);
    address internal constant CDP = address(0xCDD);
    address internal constant REVDIST = address(0xDDD);
    bytes32 internal constant GS = MembraneConstants.GLOBAL_SENIOR_KEY;

    function setUp() public {
        vm.warp(10 days);
        Collateral.AssetParams[] memory genesis = new Collateral.AssetParams[](2);
        for (uint256 i; i < 2; ++i) {
            genesis[i].denom = i == 0 ? bytes32("eth") : bytes32("btc");
            genesis[i].temp_ltv = 5e17;
            genesis[i].max_threshold_to_delay = 95e16;
            genesis[i].oracle_source = address(0xFEED);
            genesis[i].enabled = true;
        }
        col = new Collateral(OWNER, GOV, genesis);
        cdt = new MembraneToken("CDT", "CDT", OWNER);
        MembraneToken paired = new MembraneToken("P", "P", OWNER);
        Transmuter.TConfig memory cfg = Transmuter.TConfig({
            discounts_contract: address(0),
            cdp_contract: CDP,
            collateral_contract: address(col),
            acquisition_contract: address(0),
            revenue_distributor: REVDIST,
            cdt_denom: bytes32("CDT"),
            paired_asset_denom: bytes32("USDC"),
            usage_fee: 1e16,
            affiliate_fee: 0,
            send_swap_fee: false,
            revenue_distributor_fee_percentage: 1e17,
            max_management_fee: 1e17,
            switching_period: 14 days,
            switching_execution_window: 2 days
        });
        tr = new Transmuter(OWNER, GOV, cfg, IERC20(address(cdt)), IERC20(address(paired)));

        bytes32 minter = cdt.MINTER_ROLE();
        vm.prank(OWNER);
        cdt.grantRole(minter, OWNER);
        vm.startPrank(OWNER);
        cdt.mint(address(0xA1), 1e30);
        cdt.mint(address(0xA2), 1e30);
        cdt.mint(address(0xA3), 1e30);
        cdt.mint(REVDIST, 1e30);
        vm.stopPrank();
        vm.prank(REVDIST);
        cdt.approve(address(tr), type(uint256).max);

        // `repayUserDebt` routes CDT to the Cdp; CDP is also the prank
        // address for the absorbers, so the stand-in is etched there.
        vm.etch(CDP, address(new GsInvMockCdpRepay(address(cdt))).code);

        handler = new GlobalSeniorHandler(tr, cdt, CDP, REVDIST);
        targetContract(address(handler));
    }

    function _staked(bytes32 a, bool j) internal view returns (uint256 s) {
        (, s) = tr.trancheStates(a, j);
    }

    /// Equality, not a bound: an attacker profits from EITHER side (a ledger
    /// above the per-tranche sum mints claims from nothing; below it strands
    /// value). Every live tranche key is enumerated, including GS.
    function invariant_gs_trancheSumMatchesTotal() public view {
        uint256 sum = _staked(GS, false) + _staked("eth", true) + _staked("eth", false)
            + _staked("btc", true) + _staked("btc", false);
        assertEq(sum, tr.totalTrancheStaked());
    }

    function invariant_gs_perEventSplitBounds() public view {
        assertFalse(handler.splitViolated(), handler.splitWhy());
    }

    /// Escrow is a ledger: exactly what was refilled minus what was claimed.
    /// Over-claim (the top-up class) drives it DOWN, a lost payout UP.
    function invariant_gs_escrowIsLedger() public view {
        assertEq(tr.seniorRefillEscrow(), handler.ghostRefilled() - handler.ghostClaimed());
        assertGe(IERC20(address(cdt)).balanceOf(address(tr)), tr.seniorRefillEscrow());
    }

    /// Holes: opened minus healed, exactly.
    function invariant_gs_holeLedger() public view {
        assertEq(tr.totalOutstandingHole(), handler.ghostHoleOpened() - handler.ghostRefilled());
    }

    /// Swap-fee pot is a ledger: every fee put in is either credited to a
    /// tranche or still in the pot. A listed tranche over-credited drives the
    /// right side UP past accrued; fees destroyed drive it DOWN.
    function invariant_gs_swapFeeConservation() public view {
        assertEq(handler.ghostFeesAccrued(), handler.ghostFeesCredited() + tr.undistributedFees());
    }

    function invariant_gs_exposureNeverExceedsPool() public view {
        uint256 g = _staked(GS, false);
        assertLe(tr.globalSeniorExposure("eth"), g);
        assertLe(tr.globalSeniorExposure("btc"), g);
        assertLe(tr.globalSeniorExposure("eth") + tr.globalSeniorExposure("btc"), g + 1, "no leverage");
    }
}

/// Stand-in for `Cdp.repay` (pulls the CDT like Tokenfactory.pull). The Cdp's
/// own ledger keying is driven against the REAL Cdp in
/// `Cdp.t.sol:testFuzz_repay_ledgerKeyedByPosition`.
contract GsInvMockCdpRepay {
    IERC20 public immutable cdt;

    constructor(address cdt_) {
        cdt = IERC20(cdt_);
    }

    function repay(uint256, address, uint256 amount, bytes32) external {
        cdt.transferFrom(msg.sender, address(this), amount);
    }
}
