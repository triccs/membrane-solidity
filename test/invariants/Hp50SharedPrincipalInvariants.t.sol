// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {LiqQueue} from "../../contracts/LiqQueue.sol";
import {LiquidationEscrow} from "../../contracts/LiquidationEscrow.sol";
import {Transmuter} from "../../contracts/Transmuter.sol";
import {LqProfileRegistry} from "../../contracts/LqProfileRegistry.sol";
import {TranchePotAdapter} from "../../contracts/TranchePotAdapter.sol";
import {MembraneToken} from "../../contracts/lib/Tokenfactory.sol";
import {MockCollateralI} from "./TransmuterInvariants.t.sol";

/// @title  Hp50Handler
/// @notice HP-50 gate handler. Drives the REAL LiqQueue + REAL Transmuter +
///         REAL LqProfileRegistry — no mocks, FULL CONTRACTS — over THREE queue
///         assets, with all THREE capital sources sharing slots:
///
///           * ordinary escrowed `submitBid` bidders,
///           * transmuter VIRT legs whose TRANCHE asset is DECOUPLED from the
///             queue asset (a WETH-tranche stake bidding on WBTC),
///           * direct-depositor PHY legs escrowed in the queue itself.
///
///         Each principal is elected across several `(asset, tier)` legs at FULL
///         size, so the fuzzer is constantly in the state HP-50 is about: one
///         pot of capital that several queues each believe they can consume in
///         full, and which must deplete everywhere the moment it is consumed
///         anywhere.
contract Hp50Handler is Test {
    LiqQueue internal immutable q;
    Transmuter internal immutable tr;
    LqProfileRegistry internal immutable registry;
    MembraneToken internal immutable cdt;
    address internal immutable owner;
    address internal immutable positions;

    bytes32[3] public ASSETS;
    MembraneToken[3] internal collTok;
    uint256 internal constant MAX_PREMIUM = 2;

    address[2] public bidders; // escrowed bidders
    address[2] public electors; // transmuter depositors (junior / senior)
    address[2] public directs; // direct (PHY) depositors

    uint256 public lastBidId;

    // --- ghosts -------------------------------------------------------
    /// @notice Σ CDT physically escrowed by `submitBid`.
    uint256 public escrowedIn;
    /// @notice Σ CDT refunded by `retractBid`.
    uint256 public retractedOut;
    /// @notice Σ CDT consumed by the ESCROWED leg across every slot.
    uint256 public escrowedConsumed;
    /// @notice Σ CDT consumed by the direct-depositor (PHY) leg.
    uint256 public phyConsumed;
    /// @notice Σ CDT consumed by the transmuter (VIRT) leg.
    uint256 public virtConsumed;
    /// @notice Σ CDT deposited as / withdrawn from bidding principal.
    uint256 public principalIn;
    uint256 public principalOut;
    /// @notice Σ collateral delivered into the queue, and refunded out of it.
    mapping(bytes32 => uint256) public collateralIn;
    mapping(bytes32 => uint256) public collateralRefunded;

    /// @notice Ghost: any slot where a source's collateral-per-CDT rate differed
    ///         from another source's rate at the SAME premium.
    uint256 public rateViolations;
    /// @notice Ghost: any principal whose cumulative fills exceeded the
    ///         principal that ever backed it.
    uint256 public overspendViolations;
    /// @notice Ghost: any leg believing more than its principal's remainder.
    uint256 public overstateViolations;
    /// @notice Coverage witnesses.
    uint256 public mixedFills;
    uint256 public crossLegFills;

    /// @notice Per direct depositor: cumulative principal in, cumulative filled.
    mapping(address => uint256) public phyPrincipalEver;
    mapping(address => uint256) public phyFilledEver;
    mapping(address => uint256) public phyWithdrawnEver;

    constructor(
        LiqQueue q_,
        Transmuter tr_,
        LqProfileRegistry registry_,
        MembraneToken cdt_,
        MembraneToken[3] memory coll_,
        bytes32[3] memory assets_,
        address owner_,
        address positions_
    ) {
        q = q_;
        tr = tr_;
        registry = registry_;
        cdt = cdt_;
        collTok = coll_;
        ASSETS = assets_;
        owner = owner_;
        positions = positions_;

        bidders[0] = address(0xB1D1);
        bidders[1] = address(0xB1D2);
        electors[0] = address(0xE1E1);
        electors[1] = address(0xE2E2);
        directs[0] = address(0xD1D1);
        directs[1] = address(0xD2D2);

        vm.startPrank(owner);
        cdt.grantRole(cdt.MINTER_ROLE(), address(this));
        for (uint256 i = 0; i < 3; ++i) {
            collTok[i].grantRole(collTok[i].MINTER_ROLE(), address(this));
        }
        vm.stopPrank();

        // N4: bidders AND direct depositors approve the ESCROW, which is what
        // pulls the CDT. Cached outside the prank — a view read consumes it.
        address escrowAddr = address(q.escrow());
        for (uint256 i = 0; i < 2; ++i) {
            cdt.mint(bidders[i], 1e27);
            vm.prank(bidders[i]);
            cdt.approve(escrowAddr, type(uint256).max);
            cdt.mint(directs[i], 1e27);
            vm.prank(directs[i]);
            cdt.approve(escrowAddr, type(uint256).max);
        }
    }

    function _asset(uint256 seed) internal view returns (bytes32) {
        return ASSETS[seed % 3];
    }

    function _coll(bytes32 a) internal view returns (MembraneToken) {
        for (uint256 i = 0; i < 3; ++i) {
            if (ASSETS[i] == a) return collTok[i];
        }
        return collTok[0];
    }

    // -----------------------------------------------------------------
    // Actions — ESCROWED leg
    // -----------------------------------------------------------------

    function submitBid(uint256 userSeed, uint256 assetSeed, uint256 premiumSeed, uint256 amount) external {
        amount = bound(amount, 1e18, 50e18);
        bytes32 a = _asset(assetSeed);
        uint256 premium = bound(premiumSeed, 0, MAX_PREMIUM);
        vm.prank(bidders[userSeed % 2]);
        try q.submitBid(a, premium, amount, address(0)) returns (uint256 id) {
            lastBidId = id;
            escrowedIn += amount;
        } catch {}
    }

    function retractBid(uint256 userSeed, uint256 assetSeed, uint256 idSeed, uint256 amount) external {
        if (lastBidId == 0) return;
        bytes32 a = _asset(assetSeed);
        uint256 id = bound(idSeed, 1, lastBidId);
        amount = bound(amount, 0, 50e18);
        vm.prank(bidders[userSeed % 2]);
        try q.retractBid(a, id, amount) returns (uint256 got) {
            retractedOut += got;
        } catch {}
    }

    // -----------------------------------------------------------------
    // Actions — VIRT leg (transmuter), QUEUE ASSET DECOUPLED FROM TRANCHE
    // -----------------------------------------------------------------

    /// @notice Elect / retract a leg on ANY queue asset backed by the depositor's
    ///         `(trancheAsset, junior)` position. `trancheSeed` and `queueSeed`
    ///         are independent — that IS the HP-50 decoupling.
    function elect(uint256 whoSeed, uint256 trancheSeed, uint256 queueSeed, uint256 tierSeed, uint256 amount, bool up)
        external
    {
        bool junior = whoSeed % 2 == 0;
        address u = electors[junior ? 0 : 1];
        bytes32 trancheAsset = _asset(trancheSeed);
        bytes32 queueAsset = _asset(queueSeed);
        uint256 tier = bound(tierSeed, 0, MAX_PREMIUM);
        amount = bound(amount, 1e18, 60e18);
        vm.prank(u);
        if (up) {
            try tr.toggleLqBid(trancheAsset, junior, queueAsset, tier, amount) {} catch {}
        } else {
            try tr.untoggleLqBid(trancheAsset, junior, queueAsset, tier, amount) {} catch {}
        }
    }

    // -----------------------------------------------------------------
    // Actions — PHY leg (direct depositor; THE LQ IS THE ESCROW)
    // -----------------------------------------------------------------

    function depositForBidding(uint256 whoSeed, uint256 amount) external {
        address u = directs[whoSeed % 2];
        amount = bound(amount, 1e18, 100e18);
        vm.prank(u);
        try q.depositForBidding(amount) {
            principalIn += amount;
            phyPrincipalEver[u] += amount;
        } catch {}
    }

    function withdrawBidding(uint256 whoSeed, uint256 amount) external {
        address u = directs[whoSeed % 2];
        amount = bound(amount, 1, 100e18);
        vm.prank(u);
        try q.withdrawBiddingPrincipal(amount) {
            principalOut += amount;
            phyWithdrawnEver[u] += amount;
        } catch {}
    }

    function electPhy(uint256 whoSeed, uint256 assetSeed, uint256 tierSeed, uint256 amount, bool up) external {
        address u = directs[whoSeed % 2];
        bytes32 a = _asset(assetSeed);
        uint256 tier = bound(tierSeed, 0, MAX_PREMIUM);
        amount = bound(amount, 1e18, 100e18);
        vm.prank(u);
        if (up) {
            try q.electLeg(a, tier, amount) {} catch {}
        } else {
            try q.retractLeg(a, tier, amount) returns (uint256) {} catch {}
        }
    }

    // -----------------------------------------------------------------
    // Actions — deliberately manufactured mixed slot (coverage)
    // -----------------------------------------------------------------

    /// @notice Seat ALL THREE sources at the SAME premium on the SAME asset, with
    ///         the VIRT leg's tranche asset DIFFERENT from the queue asset. Purely
    ///         random actions collide on a slot too rarely for the same-rate
    ///         property to be meaningful.
    function seatMixedSlot(uint256 assetSeed, uint256 premiumSeed, uint256 amt) external {
        bytes32 a = _asset(assetSeed);
        bytes32 tranche = _asset((assetSeed % 3) + 1); // deliberately a DIFFERENT tranche
        uint256 premium = bound(premiumSeed, 0, MAX_PREMIUM);
        amt = bound(amt, 2e18, 40e18);

        vm.prank(electors[0]);
        try tr.toggleLqBid(tranche, true, a, premium, amt) {} catch {}

        vm.prank(directs[0]);
        try q.depositForBidding(amt) {
            principalIn += amt;
            phyPrincipalEver[directs[0]] += amt;
        } catch {}
        vm.prank(directs[0]);
        try q.electLeg(a, premium, amt) {} catch {}

        vm.prank(bidders[0]);
        try q.submitBid(a, premium, amt, address(0)) returns (uint256 id) {
            lastBidId = id;
            escrowedIn += amt;
        } catch {}
    }

    /// @notice Elect ONE direct principal across MANY legs at FULL size — the
    ///         state the cross-leg depletion is about.
    function seatCrossLegPrincipal(uint256 whoSeed, uint256 amt, uint256 tierSeed) external {
        address u = directs[whoSeed % 2];
        amt = bound(amt, 2e18, 60e18);
        uint256 tier = bound(tierSeed, 0, MAX_PREMIUM);
        vm.prank(u);
        try q.depositForBidding(amt) {
            principalIn += amt;
            phyPrincipalEver[u] += amt;
        } catch {}
        uint256 principal = q.biddingPrincipal(u);
        for (uint256 i = 0; i < 3; ++i) {
            vm.prank(u);
            try q.electLeg(ASSETS[i], tier, principal) {} catch {}
        }
    }

    // -----------------------------------------------------------------
    // The walk
    // -----------------------------------------------------------------

    function liquidate(uint256 assetSeed, uint256 maxAmount, uint256 sentAmount) external {
        bytes32 a = _asset(assetSeed);
        maxAmount = bound(maxAmount, 1e18, 3_000e18);
        sentAmount = bound(sentAmount, 1e18, 3_000e18);

        MembraneToken ct = _coll(a);
        ct.mint(address(q), sentAmount);
        collateralIn[a] += sentAmount;

        uint256 callerBefore = ct.balanceOf(positions);

        vm.recordLogs();
        vm.prank(positions);
        try q.liquidate(a, maxAmount, sentAmount, address(0)) returns (uint256, uint256) {
            _accountWalk();
        } catch {
            collateralIn[a] -= sentAmount;
            return;
        }
        collateralRefunded[a] += ct.balanceOf(positions) - callerBefore;
    }

    function claim(uint256 whoSeed, uint256 assetSeed, uint256 idSeed) external {
        bytes32 a = _asset(assetSeed);
        address[6] memory all =
            [bidders[0], bidders[1], electors[0], electors[1], directs[0], directs[1]];
        address u = all[whoSeed % 6];
        uint256[] memory ids;
        if (lastBidId > 0 && idSeed % 2 == 0) {
            ids = new uint256[](1);
            ids[0] = bound(idSeed, 1, lastBidId);
        } else {
            ids = new uint256[](0);
        }
        vm.prank(u);
        try q.claimLiquidations(a, ids) returns (uint256) {} catch {}
    }

    /// @notice The pot moves under the queue's feet (swaps / exits).
    function movePot(uint256 amount, bool drain) external {
        amount = bound(amount, 1e18, 300e18);
        if (drain) {
            uint256 bal = cdt.balanceOf(address(tr));
            if (amount > bal) amount = bal;
            if (amount == 0) return;
            vm.prank(address(tr));
            cdt.transfer(address(0xDEAD), amount);
        } else {
            cdt.mint(address(tr), amount);
        }
    }

    function tick(uint256 dt) external {
        skip(bound(dt, 1, 1 days));
    }

    // -----------------------------------------------------------------
    // Event accounting — the per-slot properties only the logs can witness
    // -----------------------------------------------------------------

    function _accountWalk() internal {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes32 slotTopic = keccak256("SlotConsumed(bytes32,uint256,uint256,uint256)");
        bytes32 virtTopic = keccak256("LqVirtualFilled(bytes32,uint256,uint256,uint256,uint256)");
        bytes32 phyTopic = keccak256("LqPhysicalFilled(bytes32,uint256,uint256,uint256)");
        bytes32 bidTopic = keccak256("LqVirtualBidFilled(bytes32,uint256,address,bool,uint256,uint256)");

        for (uint256 i = 0; i < logs.length; ++i) {
            if (logs[i].topics[0] != slotTopic) continue;
            uint256 premium = uint256(logs[i].topics[2]);
            (uint256 slotCdt, uint256 slotColl) = abi.decode(logs[i].data, (uint256, uint256));

            uint256 vFilled;
            uint256 vColl;
            uint256 pFilled;
            uint256 pColl;
            for (uint256 j = 0; j < logs.length; ++j) {
                if (logs[j].topics.length < 3) continue;
                if (uint256(logs[j].topics[2]) != premium) continue;
                if (logs[j].topics[0] == virtTopic) {
                    (, uint256 f, uint256 c) = abi.decode(logs[j].data, (uint256, uint256, uint256));
                    vFilled = f;
                    vColl = c;
                } else if (logs[j].topics[0] == phyTopic) {
                    (uint256 f, uint256 c) = abi.decode(logs[j].data, (uint256, uint256));
                    pFilled = f;
                    pColl = c;
                }
            }
            virtConsumed += vFilled;
            phyConsumed += pFilled;
            uint256 nFilled = slotCdt - vFilled - pFilled;
            escrowedConsumed += nFilled;

            // SAME PREMIUM => SAME RATE, across every pair of sources present.
            uint256 nColl = slotColl - vColl - pColl;
            uint256 present;
            if (nFilled > 0) present++;
            if (vFilled > 0) present++;
            if (pFilled > 0) present++;
            if (present >= 2) mixedFills++;
            _checkRate(nColl, nFilled, vColl, vFilled, slotCdt);
            _checkRate(nColl, nFilled, pColl, pFilled, slotCdt);
            _checkRate(vColl, vFilled, pColl, pFilled, slotCdt);
        }

        // Per-depositor PHY fills (for the Σ fills <= principal ghost).
        for (uint256 i = 0; i < logs.length; ++i) {
            if (logs[i].topics.length < 4 || logs[i].topics[0] != bidTopic) continue;
            address who = address(uint160(uint256(logs[i].topics[3])));
            (, uint256 drawn,) = abi.decode(logs[i].data, (bool, uint256, uint256));
            if (who == directs[0] || who == directs[1]) phyFilledEver[who] += drawn;
        }
    }

    /// @dev Cross-multiplied rate equality; the only admissible gap is the
    ///      floor-division applied when the slot collateral was split, which is
    ///      strictly bounded by the slot's CDT consumption.
    function _checkRate(uint256 cA, uint256 fA, uint256 cB, uint256 fB, uint256 slotCdt) internal {
        if (fA == 0 || fB == 0) return;
        uint256 lhs = cA * fB;
        uint256 rhs = cB * fA;
        uint256 gap = lhs > rhs ? lhs - rhs : rhs - lhs;
        if (gap > slotCdt * 2) rateViolations++;
    }

    // -----------------------------------------------------------------
    // Ghost readers
    // -----------------------------------------------------------------

    function escrowedConsumedTotal() external view returns (uint256) {
        return escrowedConsumed;
    }

    /// @notice Σ of every outstanding collateral claim the queue owes for
    ///         `asset` — per-bid pending across the escrowed slots AND both
    ///         shadow bases, plus every claimant's drained aggregate.
    function outstandingClaims(bytes32 asset) external view returns (uint256 total) {
        for (uint256 p = 0; p <= MAX_PREMIUM; ++p) {
            total += _pending(asset, p);
            // The HP-50 leg book moved to `LqProfileRegistry` (2026-07-25). Its
            // per-bid pending MUST still be counted here or this reader would
            // UNDERCOUNT and `invariant_collateral_claims_are_covered` would
            // pass vacuously.
            total += _legPending(asset, p, false);
            total += _legPending(asset, p, true);
        }
        address[6] memory all =
            [bidders[0], bidders[1], electors[0], electors[1], directs[0], directs[1]];
        for (uint256 i = 0; i < 6; ++i) {
            total += q.claimableCollateral(asset, all[i]);
            total += registry.legClaimable(asset, all[i]);
        }
        total += q.claimableCollateral(asset, address(q));
        total += registry.legClaimable(asset, address(q));
    }

    function _pending(bytes32 asset, uint256 premium) internal view returns (uint256 total) {
        (,,,,, uint256 n,) = q.getSlot(asset, premium);
        for (uint256 i = 0; i < n; ++i) {
            LiqQueue.Bid memory b = q.getActiveBid(asset, premium, i);
            total += q.pendingCollateral(asset, b.id);
        }
    }

    /// @dev Σ un-claimed collateral on the LIVE leg bids of one shadow slot.
    function _legPending(bytes32 asset, uint256 premium, bool phy) internal view returns (uint256 total) {
        uint256 n = registry.legBidCount(asset, premium, phy);
        for (uint256 i = 0; i < n; ++i) {
            (,,, uint256 pending,,) = registry.legBidAt(asset, premium, phy, i);
            total += pending;
        }
    }

    /// @notice HP-50 SAFETY PROPERTY, per direct principal:
    ///         `Σ fills + withdrawals + live principal <= Σ deposits`.
    function phyOverspent() external view returns (bool) {
        for (uint256 i = 0; i < 2; ++i) {
            address u = directs[i];
            uint256 spent = phyFilledEver[u] + phyWithdrawnEver[u] + q.biddingPrincipal(u);
            if (spent > phyPrincipalEver[u]) return true;
        }
        return false;
    }

    /// @notice NEVER-OVERSTATE, PER LEG: no leg of a principal may believe more
    ///         than the principal's live remainder.
    function phyLegOverstated() external view returns (bool) {
        for (uint256 i = 0; i < 2; ++i) {
            address u = directs[i];
            uint256 principal = q.biddingPrincipal(u);
            for (uint256 k = 0; k < 3; ++k) {
                for (uint256 p = 0; p <= MAX_PREMIUM; ++p) {
                    if (q.legDepthOf(u, bytes32(0), false, true, ASSETS[k], p) > principal) return true;
                }
            }
        }
        return false;
    }

    /// @notice The same, for the transmuter (VIRT) legs: a leg may never believe
    ///         more than the depositor's live tranche stake.
    function virtLegOverstated() external view returns (bool) {
        for (uint256 i = 0; i < 2; ++i) {
            address u = electors[i];
            bool junior = i == 0;
            for (uint256 t = 0; t < 3; ++t) {
                uint256 stake = tr.userStakeCdt(u, ASSETS[t], junior);
                for (uint256 k = 0; k < 3; ++k) {
                    for (uint256 p = 0; p <= MAX_PREMIUM; ++p) {
                        if (q.legDepthOf(u, ASSETS[t], junior, false, ASSETS[k], p) > stake) return true;
                    }
                }
            }
        }
        return false;
    }

    /// @notice Σ unconsumed direct-depositor principal.
    function livePhyPrincipal() external view returns (uint256 total) {
        total = q.biddingPrincipal(directs[0]) + q.biddingPrincipal(directs[1]);
    }
}

/// @title  Hp50SharedPrincipalInvariantsTest
/// @notice THE HP-50 GATE. Every invariant here is about shared-principal
///         cross-asset bidding: one principal committed in full to many legs,
///         eagerly depleted everywhere it is consumed anywhere, with the two
///         escrow ledgers held strictly apart.
contract Hp50SharedPrincipalInvariantsTest is Test {
    LiqQueue internal q;
    LiquidationEscrow internal esc;
    Transmuter internal tr;
    LqProfileRegistry internal registry;
    TranchePotAdapter internal adapter;
    MembraneToken internal cdt;
    MembraneToken internal paired;
    MembraneToken[3] internal coll;
    MockCollateralI internal collateralContract;
    Hp50Handler internal handler;

    address internal constant OWNER = address(uint160(uint256(keccak256("hp50.owner"))));
    address internal constant GOV = address(uint160(uint256(keccak256("hp50.governance"))));
    address internal constant POSITIONS = address(uint160(uint256(keccak256("hp50.positions"))));

    bytes32[3] internal ASSETS = [bytes32("WETH"), bytes32("WBTC"), bytes32("ATOM")];

    function setUp() public {
        vm.warp(1_700_000_000);
        cdt = new MembraneToken("CDT", "CDT", OWNER);
        paired = new MembraneToken("Paired", "PAIR", OWNER);
        coll[0] = new MembraneToken("WETH", "WETH", OWNER);
        coll[1] = new MembraneToken("WBTC", "WBTC", OWNER);
        coll[2] = new MembraneToken("ATOM", "ATOM", OWNER);
        collateralContract = new MockCollateralI();

        Transmuter.TConfig memory tcfg = Transmuter.TConfig({
            discounts_contract: address(0),
            cdp_contract: address(0xCDD),
            collateral_contract: address(collateralContract),
            acquisition_contract: address(0xACC),
            revenue_distributor: address(0xDDD),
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
        tr = new Transmuter(OWNER, GOV, tcfg, IERC20(address(cdt)), IERC20(address(paired)));
        registry = new LqProfileRegistry(OWNER, GOV);
        adapter = new TranchePotAdapter(address(cdt), address(tr));

        LiqQueue.Config memory cfg = LiqQueue.Config({
            positionsContract: address(0),
            osmosisProxyContract: address(0),
            waitingPeriod: 1 days,
            bidAsset: IERC20(address(0)),
            minimumBid: 1e18,
            maximumWaitingBids: 4
        });
        esc = new LiquidationEscrow(IERC20(address(cdt)), address(this));
        q = new LiqQueue(OWNER, GOV, IERC20(address(cdt)), cfg, address(esc));
        esc.setQueue(address(q));

        vm.startPrank(OWNER);
        q.initialize(POSITIONS);
        cdt.grantRole(cdt.BURNER_ROLE(), address(q));
        cdt.grantRole(cdt.BURNER_ROLE(), address(esc));
        cdt.grantRole(cdt.MINTER_ROLE(), OWNER);
        for (uint256 i = 0; i < 3; ++i) {
            q.addQueue(ASSETS[i], 3, 1_000_000e18, IERC20(address(coll[i])));
        }
        registry.initialize(address(adapter));
        registry.setLiquidator(address(q));
        registry.setVirtualSeeder(address(tr));
        tr.setLqRegistry(address(registry));
        tr.setLiquidationConsumer(address(q));
        q.setLqBackstop(address(registry), address(tr));
        vm.stopPrank();

        // Seat the two transmuter depositors across TWO tranche assets each, so
        // the decoupled (tranche != queue) elections have real stake behind them.
        _seat(address(0xE1E1), true, 400e18);
        _seat(address(0xE2E2), false, 600e18);

        handler = new Hp50Handler(q, tr, registry, cdt, coll, ASSETS, OWNER, POSITIONS);
        targetContract(address(handler));
    }

    function _seat(address u, bool junior, uint256 amount) internal {
        vm.prank(OWNER);
        cdt.mint(u, amount * 2);
        bytes32[] memory a = new bytes32[](2);
        bool[] memory j = new bool[](2);
        uint256[] memory v = new uint256[](2);
        a[0] = ASSETS[0];
        a[1] = ASSETS[1];
        j[0] = junior;
        j[1] = junior;
        v[0] = amount;
        v[1] = amount;
        vm.startPrank(u);
        cdt.approve(address(tr), amount * 2);
        tr.enterVault(u, amount * 2, 0, a, j, v, bytes32(0));
        vm.stopPrank();
    }

    // =================================================================
    // 1. THE HP-50 SAFETY PROPERTY
    // =================================================================

    /// @notice `Σ fills across ALL legs of a principal <= that principal`.
    ///         Stated as a closed book per direct depositor: everything that ever
    ///         went in is still there, was filled, or was withdrawn — never more.
    function invariant_sigma_fills_never_exceeds_the_principal() public view {
        assertFalse(handler.phyOverspent(), "HP-50: a shared principal was spent more than once");
    }

    /// @notice NEVER-OVERSTATE, PER LEG. No leg may believe more CDT than the
    ///         principal backing it still has. This is the inductive step that
    ///         makes the property above hold: the eager cross-leg patch keeps
    ///         every leg at or below the live principal after every fill.
    function invariant_no_leg_believes_more_than_its_principal() public view {
        assertFalse(handler.phyLegOverstated(), "a PHY leg believed more than the live principal");
        assertFalse(handler.virtLegOverstated(), "a VIRT leg believed more than the depositor's stake");
    }

    // =================================================================
    // 2. THE TWO ESCROW LEDGERS ARE DISJOINT
    // =================================================================

    /// @notice `ESCROW CDT balance >= submitBid escrow + unconsumed bidding
    ///         principal`. The `submitBid` escrow and the HP-50 direct-depositor
    ///         escrow never overlap and neither leaks into the other.
    /// @dev    N4: custody moved to `LiquidationEscrow`, so this now asserts
    ///         against the ESCROW's balance and the ESCROW's own two ledgers —
    ///         which is also exactly what the escrow's onchain `HeldLedgerMismatch`
    ///         tripwire checks on every money path. The queue must hold NOTHING.
    function invariant_two_cdt_ledgers_never_overlap() public view {
        uint256 escrowed;
        for (uint256 i = 0; i < 3; ++i) {
            escrowed += q.escrowedBidSupply(ASSETS[i]);
        }
        assertEq(cdt.balanceOf(address(q)), 0, "the QUEUE must custody no CDT at all");
        assertGe(
            cdt.balanceOf(address(esc)),
            escrowed + q.biddingEscrowTotal(),
            "ESCROW balance does not cover BOTH escrow ledgers"
        );
        // The escrow's OWN mirrored ledgers, which is what its runtime tripwire
        // asserts against. `ordinaryEscrowTotal` also covers WAITING bids, which
        // `escrowedBidSupply` excludes, hence `>=` there.
        assertGe(
            cdt.balanceOf(address(esc)),
            esc.ordinaryEscrowTotal() + esc.biddingEscrowTotal(),
            "the escrow's own tripwire predicate is violated"
        );
        esc.assertBacked();
        assertGe(esc.ordinaryEscrowTotal(), escrowed, "custody ledger under-counts the submitBid escrow");
        assertEq(esc.biddingEscrowTotal(), q.biddingEscrowTotal(), "custody and accounting PHY ledgers diverged");
        assertEq(
            q.biddingEscrowTotal(), handler.livePhyPrincipal(), "the bidding-principal aggregate drifted from its parts"
        );
    }

    /// @notice Exact CDT conservation for the queue: what it holds equals what
    ///         was escrowed by `submitBid` plus what was deposited as bidding
    ///         principal, minus retractions, withdrawals and consumption.
    function invariant_queue_cdt_conservation() public view {
        uint256 expected = handler.escrowedIn() + handler.principalIn() - handler.retractedOut()
            - handler.principalOut() - handler.escrowedConsumedTotal() - handler.phyConsumed();
        // N4: the book is unchanged; only the custodian's address moved.
        assertEq(cdt.balanceOf(address(esc)), expected, "escrow CDT conservation broken");
        assertEq(cdt.balanceOf(address(q)), 0, "the queue must custody no CDT at all");
    }

    // =================================================================
    // 3. PRO-RATA EQUALITY ACROSS ALL THREE CAPITAL SOURCES
    // =================================================================

    /// @notice SAME PREMIUM => SAME RATE for an escrowed bid, a direct-depositor
    ///         leg and a transmuter leg sharing a slot. No priority, no
    ///         junior/senior ordering.
    function invariant_same_premium_same_prorata_rate() public view {
        assertEq(handler.rateViolations(), 0, "capital sources at the same premium got different collateral rates");
    }

    // =================================================================
    // 4. THE NEVER-OVERSTATE SEAM AND COLLATERAL SOLVENCY
    // =================================================================

    /// @notice The queue never advertises more than `escrowed + pot x 80% +
    ///         direct-depositor escrow`.
    function invariant_queue_never_overstates_depth() public view {
        for (uint256 i = 0; i < 3; ++i) {
            bytes32 a = ASSETS[i];
            assertLe(
                q.totalBidSupply(a),
                q.escrowedBidSupply(a) + registry.potUsable() + q.physicalBidSupply(a),
                "advertised supply exceeds the never-overstate ceiling"
            );
            assertLe(q.virtualBidSupply(a), registry.potUsable(), "virtual supply exceeds pot x 80%");
            assertLe(q.physicalBidSupply(a), q.biddingEscrowTotal(), "PHY depth exceeds the escrow that backs it");
        }
    }

    /// @notice Every collateral claim the queue has attributed is covered by
    ///         collateral it physically holds.
    function invariant_collateral_claims_are_covered() public view {
        for (uint256 i = 0; i < 3; ++i) {
            assertGe(
                coll[i].balanceOf(address(esc)),
                handler.outstandingClaims(ASSETS[i]),
                "attributed collateral exceeds what the escrow holds"
            );
            assertEq(coll[i].balanceOf(address(q)), 0, "the queue must custody no collateral at all");
        }
    }

    /// @notice No collateral is parked under the queue's own address.
    function invariant_no_recycle_parking() public view {
        for (uint256 i = 0; i < 3; ++i) {
            assertEq(q.claimableCollateral(ASSETS[i], address(q)), 0, "collateral parked under the queue itself");
        }
    }

    // =================================================================
    // 5. THE REGISTRY'S OWN NEVER-OVERSTATE SEAM SURVIVES
    // =================================================================

    /// @notice The registry's per-slot belief still never exceeds the true
    ///         committed depth, after the queue's cross-leg patches.
    function invariant_registry_never_overstates() public view {
        for (uint256 i = 0; i < 3; ++i) {
            for (uint256 p = 0; p <= 2; ++p) {
                assertLe(
                    registry.beliefOf(ASSETS[i], p),
                    registry.trueContribOf(ASSETS[i], p),
                    "registry belief exceeded true committed depth"
                );
            }
        }
        assertEq(
            registry.cdtFilled(),
            registry.physConsumed() + registry.potDrawn() + registry.extPotDrawn(),
            "registry conservation broken"
        );
    }

    // =================================================================
    // 6. Coverage witnesses — the properties above must not be vacuous.
    // =================================================================

    /// @notice ANTI-VACUITY. Drives a scripted sequence that puts all three
    ///         capital sources in one slot AND one principal on three legs, then
    ///         liquidates, and proves the detectors fire without finding a
    ///         violation.
    function test_gate_is_not_vacuous() public {
        handler.seatMixedSlot(0, 1, 20e18);
        handler.seatCrossLegPrincipal(1, 40e18, 1);
        handler.liquidate(0, 1_000e18, 1_000e18);

        assertGt(handler.mixedFills(), 0, "the mixed-slot detector must fire");
        assertGt(handler.phyConsumed(), 0, "the direct-depositor leg must actually fill");
        assertGt(handler.virtConsumed(), 0, "the transmuter leg must actually fill");
        assertEq(handler.rateViolations(), 0, "and all sources must get the same rate");
        assertFalse(handler.phyOverspent(), "and no principal may be spent twice");
        assertFalse(handler.phyLegOverstated(), "and no leg may overstate");

        // The cross-leg principal must have depleted on the OTHER two assets.
        handler.liquidate(1, 1_000e18, 1_000e18);
        handler.liquidate(2, 1_000e18, 1_000e18);
        assertFalse(handler.phyOverspent(), "Sigma fills across all three legs stayed within the principal");
    }
}
