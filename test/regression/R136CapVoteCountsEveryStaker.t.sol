// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {LtvDisco, IAuctionForLtvDisco} from "../../contracts/LtvDisco.sol";
import {ICdpAuctionShortfallHandler} from "../../contracts/interfaces/IPhaseD.sol";
import {MembraneToken} from "../../contracts/lib/Tokenfactory.sol";
import {DiscoCapVoting} from "../../contracts/DiscoCapVoting.sol";

contract R136Auction is IAuctionForLtvDisco {
    function startMBRNSale(uint256, bytes32, uint256) external {}
}

contract R136CdpSink is ICdpAuctionShortfallHandler {
    function handleAuctionShortfall(bytes32, uint256) external {}
}

/// @dev The CDP's cap seam (`setVotedSupplyCap` and the two getters), as the
///      real Cdp exposes it. The contracts under test are the real
///      DiscoCapVoting and the real LtvDisco. The real vote writing the real
///      Cdp is `test/regression/R64SupplyCapCountsEarlierDeposits.t.sol`.
contract R136CapCdp {
    struct SupplyCap {
        bytes32 asset_denom;
        uint256 cap;
        uint256 current;
        uint256 debt_total;
    }

    SupplyCap[] public supplyCaps;
    mapping(bytes32 => uint256) public supplyCapIndex;

    function setVotedSupplyCap(bytes32 denom, uint256 cap) external {
        if (supplyCapIndex[denom] == 0) {
            supplyCaps.push(SupplyCap({asset_denom: denom, cap: cap, current: 0, debt_total: 0}));
            supplyCapIndex[denom] = supplyCaps.length;
        } else {
            supplyCaps[supplyCapIndex[denom] - 1].cap = cap;
        }
    }
}

/// @title  R136_CapVoteCountsEveryStaker
/// @notice Board defect R136. Owner, 2026-11-23: "The 512 vote cap is clearly a
///         bug no, we'll always have more voters than that." The supply-cap
///         vote counted at most 512 deposits for each asset
///         (`DiscoCapVoting.MAX_COUNTED_DEPOSITS`). Voter 513 was refused
///         (`VoterSetFull`), six voters with 100 deposits each could fill the
///         vote, and a larger stake could remove a smaller one
///         (`castVoteEvicting`).
///
///         The REAL DiscoCapVoting on the REAL LtvDisco. This file uses only
///         the entry points that existed before the fix (`castVote`,
///         `weightedAverage`, `applyCap`, `proposedCap`), so the same tests
///         run red on the old code. The hook wiring and the removed
///         `castVoteEvicting` are reached by low-level calls for that reason.
///         The behaviour of the new tally is tested in
///         `test/DiscoCapVoting.t.sol`, and its class detector is
///         `test/invariants/DiscoCapVotingInvariants.t.sol`.
///         This suite must stay green.
contract R136CapVoteCountsEveryStakerTest is Test {
    LtvDisco internal disco;
    R136CapCdp internal cdp;
    DiscoCapVoting internal voting;
    MembraneToken internal mbrn;
    MembraneToken internal cdt;

    address internal constant OWNER = address(0xA11CE);
    address internal constant GOV = address(0xB0B);
    bytes32 internal constant ATOM = bytes32("uatom");
    bytes32 internal constant OSMO = bytes32("uosmo");
    bytes32 internal constant JUNO = bytes32("ujuno");
    bytes32 internal constant STARS = bytes32("ustars");

    /// @dev The per-transaction gas cap (EIP-7825).
    uint256 internal constant TX_GAS_CAP = 16_777_216;

    function setUp() public {
        mbrn = new MembraneToken("MBRN", "MBRN", OWNER);
        cdt = new MembraneToken("CDT", "CDT", OWNER);
        LtvDisco.Config memory cfg = LtvDisco.Config({
            minimumDeposit: 1e18,
            unstakingPeriod: 14 days,
            unstakeExecutionWindow: 2 days,
            ltvSwitchingPeriod: 14 days,
            ltvSwitchingExecutionWindow: 2 days,
            managerFeeChangePeriod: 14 days,
            managerFeeChangeExecutionWindow: 2 days,
            affiliateFee: 1e16,
            maxManagementFee: 25e16
        });
        disco = new LtvDisco(OWNER, GOV, IERC20(address(mbrn)), IERC20(address(cdt)), cfg);
        R136Auction auction = new R136Auction();
        R136CdpSink sink = new R136CdpSink();
        cdp = new R136CapCdp();
        voting = new DiscoCapVoting(address(disco), address(cdp));

        vm.startPrank(OWNER);
        address[] memory noQuotes;
        disco.initialize(
            address(0xACC), address(auction), address(sink), address(0), address(0), address(0),
            address(0), address(0), noQuotes, address(0xDEC), address(0), address(0)
        );
        mbrn.grantRole(mbrn.MINTER_ROLE(), OWNER);
        // The fix wires the vote into the LtvDisco. The old LtvDisco has no
        // such setter, so this call is low-level and its failure is ignored.
        (bool wired,) = address(disco).call(abi.encodeWithSignature("setCapVoteHook(address)", address(voting)));
        wired;
        vm.stopPrank();
        // One cap row exists already, so every asset's first `applyCap` does
        // the same storage work (the gas comparison needs that).
        cdp.setVotedSupplyCap(bytes32("seed"), 1);
    }

    function _voter(uint256 i) internal pure returns (address) {
        return address(uint160(0x500000 + i));
    }

    /// @dev `n` voters, one deposit of `each` MBRN per voter, all in slot 90.
    function _stake(bytes32 asset, uint256 from, uint256 n, uint256 each) internal {
        for (uint256 i = from; i < from + n; ++i) {
            address v = _voter(i);
            vm.prank(OWNER);
            mbrn.mint(v, each);
            vm.startPrank(v);
            mbrn.approve(address(disco), each);
            disco.submitDeposit(asset, 90, each, address(0), address(0));
            vm.stopPrank();
        }
    }

    function _age() internal {
        vm.warp(block.timestamp + voting.COMMITMENT_PERIOD_S() + 1);
    }

    /// @dev Voter i proposes `capOf(i)`. The first half proposes 100, the
    ///      second half 300, so the exact average is known.
    function _voteAll(bytes32 asset, uint256 from, uint256 n) internal {
        for (uint256 i = from; i < from + n; ++i) {
            vm.prank(_voter(i));
            voting.castVote(asset, i % 2 == 0 ? 100e18 : 300e18);
        }
    }

    function _applyGas(bytes32 asset) internal returns (uint256 used) {
        vm.cool(address(voting));
        vm.cool(address(disco));
        vm.cool(address(cdp));
        uint256 g = gasleft();
        voting.applyCap(asset);
        used = g - gasleft();
    }

    // -----------------------------------------------------------------
    // INSTANCE REGRESSIONS
    // -----------------------------------------------------------------

    /// 600 stakers with one deposit each all vote and all count.
    /// Red before the fix: voter 513 reverts `VoterSetFull(uatom, 513, 512)`.
    function test_R136_600SingleDepositVoters_allCount() public {
        _stake(ATOM, 0, 600, 10e18);
        _age();
        _voteAll(ATOM, 0, 600);
        for (uint256 i = 0; i < 600; ++i) {
            assertEq(voting.proposedCap(ATOM, _voter(i)), i % 2 == 0 ? 100e18 : 300e18, "every proposal stands");
        }
        // 300 voters at 100 and 300 voters at 300, equal stake: exactly 200.
        assertEq(voting.weightedAverage(ATOM), 200e18, "all 600 stakers are counted");
        assertEq(voting.applyCap(ATOM), 200e18, "the applied cap is the average of all 600");
        (, uint256 cap,,) = cdp.supplyCaps(cdp.supplyCapIndex(ATOM) - 1);
        assertEq(cap, 200e18, "the Cdp holds the cap");
    }

    /// 5,000 stakers. Every one counts, and `applyCap` costs the same gas as
    /// with 1 voter and with 600 voters.
    /// Red before the fix: voter 513 reverts `VoterSetFull`.
    /// Attacker direction (N10, R61): an attacker wants `applyCap` to cost
    /// MORE with every voter, until it does not fit in a transaction and the
    /// supply cap is frozen. So the gas is bounded from above by the 1-voter
    /// gas plus a small margin, not only by the transaction cap.
    function test_R136_5000Voters_allCount_andApplyCapGasIsFlat() public {
        // OSMO: 1 voter. JUNO: 600 voters. ATOM: 5,000 voters.
        _stake(OSMO, 9_000, 1, 10e18);
        _stake(JUNO, 10_000, 600, 10e18);
        _stake(ATOM, 0, 5_000, 10e18);
        _age();
        _voteAll(OSMO, 9_000, 1);
        _voteAll(JUNO, 10_000, 600);
        _voteAll(ATOM, 0, 5_000);

        assertEq(voting.weightedAverage(ATOM), 200e18, "all 5,000 stakers are counted");

        // A first `applyCap` in a test pays about 5,000 gas of one-time
        // costs that are not the contract's. Spend them on a fourth asset.
        _stake(STARS, 20_000, 1, 10e18);
        _age();
        _voteAll(STARS, 20_000, 1);
        _applyGas(STARS);

        uint256 g1 = _applyGas(OSMO);
        uint256 g600 = _applyGas(JUNO);
        uint256 g5000 = _applyGas(ATOM);
        emit log_named_uint("applyCap gas, 1 voter", g1);
        emit log_named_uint("applyCap gas, 600 voters", g600);
        emit log_named_uint("applyCap gas, 5,000 voters", g5000);
        assertLt(g5000, TX_GAS_CAP / 100, "applyCap uses under 1 % of a transaction");
        assertApproxEqAbs(g600, g1, 1_000, "600 voters cost what 1 voter costs");
        assertApproxEqAbs(g5000, g1, 1_000, "5,000 voters cost what 1 voter costs");
    }

    /// Six voters with 100 deposits each (LtvDisco's maximum for one user)
    /// held 600 of the 512 places. Now all six count and a seventh staker
    /// with one deposit counts too.
    /// Red before the fix: the sixth voter reverts `VoterSetFull`.
    function test_R136_sixVotersWith100Deposits_doNotShutOutTheNext() public {
        uint256 per = disco.MAX_USER_DEPOSITS_PER_ASSET();
        for (uint256 i = 0; i < 6; ++i) {
            address v = _voter(i);
            vm.prank(OWNER);
            mbrn.mint(v, per * 1e18);
            vm.startPrank(v);
            mbrn.approve(address(disco), per * 1e18);
            for (uint256 k = 0; k < per; ++k) {
                disco.submitDeposit(ATOM, 90, 1e18, address(0), address(0));
            }
            vm.stopPrank();
        }
        _stake(ATOM, 6, 1, 600e18); // the seventh: one deposit, as much stake as the six
        _age();

        uint256 worst;
        for (uint256 i = 0; i < 6; ++i) {
            vm.prank(_voter(i));
            uint256 g = gasleft();
            voting.castVote(ATOM, 100e18);
            uint256 used = g - gasleft();
            if (used > worst) worst = used;
        }
        emit log_named_uint("castVote gas, a voter with 100 deposits (worst of six)", worst);
        assertLt(worst, TX_GAS_CAP, "a vote with 100 deposits fits in one transaction");

        vm.prank(_voter(6));
        voting.castVote(ATOM, 300e18);
        // 600 MBRN at 100 and 600 MBRN at 300.
        assertEq(voting.weightedAverage(ATOM), 200e18, "the six and the seventh all count");
    }

    /// A larger stake cannot remove a smaller one.
    /// Red before the fix: with the vote full, `castVoteEvicting` deleted the
    /// small staker's proposal.
    function test_R136_aLargerStakeCannotRemoveASmallerOne() public {
        _stake(ATOM, 0, 512, 10e18); // 512 small stakers
        _stake(ATOM, 600, 1, 1_000e18); // one large staker
        _age();
        _voteAll(ATOM, 0, 512);
        address small = _voter(0);
        address large = _voter(600);
        assertEq(voting.proposedCap(ATOM, small), 100e18, "the small staker voted");

        // The large staker tries the removed eviction entry point.
        address[] memory evict = new address[](1);
        evict[0] = small;
        vm.prank(large);
        (bool evicted,) = address(voting).call(
            abi.encodeWithSignature("castVoteEvicting(bytes32,uint256,address[])", ATOM, uint256(900e18), evict)
        );
        evicted;
        // Its ordinary vote must still be possible.
        vm.prank(large);
        voting.castVote(ATOM, 900e18);

        assertEq(voting.proposedCap(ATOM, small), 100e18, "the small staker's proposal stands");
        // 256 x 10 at 100, 256 x 10 at 300, 1,000 at 900.
        uint256 expected = (uint256(2_560e18) * 100e18 + uint256(2_560e18) * 300e18 + uint256(1_000e18) * 900e18)
            / 6_120e18;
        assertEq(voting.weightedAverage(ATOM), expected, "every staker is counted, large and small");
    }
}
