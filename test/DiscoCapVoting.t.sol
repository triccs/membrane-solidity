// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {LtvDisco, IAuctionForLtvDisco} from "../contracts/LtvDisco.sol";
import {FrontendLens} from "../contracts/lens/FrontendLens.sol";
import {ICdpAuctionShortfallHandler} from "../contracts/interfaces/IPhaseD.sol";
import {MembraneToken} from "../contracts/lib/Tokenfactory.sol";
import {MembraneConstants} from "../contracts/lib/Constants.sol";
import {DiscoCapVoting} from "../contracts/DiscoCapVoting.sol";

/// @notice Minimal auction stub (LtvDisco.initialize wiring).
contract MockAuctionCV is IAuctionForLtvDisco {
    function startMBRNSale(uint256, bytes32, uint256) external {}
}

/// @notice Minimal LtvDisco→CDP shortfall sink.
contract MockCdpSink is ICdpAuctionShortfallHandler {
    function handleAuctionShortfall(bytes32, uint256) external {}
}

/// @notice CDP cap-sink mock that faithfully mirrors the real
///         `Cdp.setVotedSupplyCap` seam (voter gate + code-immutable ceiling +
///         upsert) so the voting contract is exercised against realistic
///         acceptance semantics. `seedCap` simulates a pre-existing owner-set
///         cap for the rate-limit guardrail.
contract MockCapCdp {
    struct SupplyCap {
        bytes32 asset_denom;
        uint256 cap;
        uint256 current;
        uint256 debt_total;
    }

    SupplyCap[] public supplyCaps;
    mapping(bytes32 => uint256) public supplyCapIndex;
    address public supplyCapVoter;

    error NotSupplyCapVoter(address caller);
    error SupplyCapAboveCeiling(uint256 cap, uint256 ceiling);

    function wireVoter(address v) external {
        supplyCapVoter = v;
    }

    function seedCap(bytes32 denom, uint256 cap) external {
        _write(denom, cap);
    }

    function setVotedSupplyCap(bytes32 denom, uint256 cap) external {
        if (msg.sender != supplyCapVoter) revert NotSupplyCapVoter(msg.sender);
        if (cap > MembraneConstants.MAX_SUPPLY_CAP) revert SupplyCapAboveCeiling(cap, MembraneConstants.MAX_SUPPLY_CAP);
        _write(denom, cap);
    }

    function capOf(bytes32 denom) external view returns (uint256) {
        uint256 idx = supplyCapIndex[denom];
        if (idx == 0) return 0;
        return supplyCaps[idx - 1].cap;
    }

    function _write(bytes32 denom, uint256 cap) internal {
        if (supplyCapIndex[denom] == 0) {
            supplyCaps.push(SupplyCap({asset_denom: denom, cap: cap, current: 0, debt_total: 0}));
            supplyCapIndex[denom] = supplyCaps.length;
        } else {
            supplyCaps[supplyCapIndex[denom] - 1].cap = cap;
        }
    }
}

contract DiscoCapVotingTest is Test {
    LtvDisco internal disco;
    FrontendLens internal lens;
    MockCapCdp internal cdp;
    DiscoCapVoting internal voting;
    MembraneToken internal mbrn;
    MembraneToken internal cdt;

    address internal constant OWNER = address(0xA11CE);
    address internal constant GOV = address(0xB0B);
    address internal constant ALICE = address(0xA1);
    address internal constant BOB = address(0xB2);
    address internal constant CARL = address(0xC3);
    address internal constant REVDIST = address(0xDEC);
    address internal constant ACQ = address(0xACC);

    bytes32 internal constant ATOM = bytes32("uatom");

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

        MockAuctionCV auction = new MockAuctionCV();
        MockCdpSink sink = new MockCdpSink();

        vm.startPrank(OWNER);
        address[] memory emptyQuotes;
        disco.initialize(
            ACQ, address(auction), address(sink), address(0), address(0), address(0),
            address(0), address(0), emptyQuotes, REVDIST, address(0), address(0)
        );
        bytes32 minter = mbrn.MINTER_ROLE();
        mbrn.grantRole(minter, OWNER);
        mbrn.mint(ALICE, 10_000_000e18);
        mbrn.mint(BOB, 10_000_000e18);
        mbrn.mint(CARL, 10_000_000e18);
        vm.stopPrank();

        vm.prank(ALICE);
        mbrn.approve(address(disco), type(uint256).max);
        vm.prank(BOB);
        mbrn.approve(address(disco), type(uint256).max);
        vm.prank(CARL);
        mbrn.approve(address(disco), type(uint256).max);

        lens = new FrontendLens(address(0), address(0), address(0));
        cdp = new MockCapCdp();
        voting = new DiscoCapVoting(address(disco), address(cdp), address(lens));
        cdp.wireVoter(address(voting));
    }

    // ----- helpers -----

    /// @dev `user` deposits `amount` of MBRN into `asset`, self-managed
    ///      (user == manager so the deposit both confers voting weight to
    ///      `user` and counts as that manager's skin).
    function _deposit(address user, bytes32 asset, uint256 amount) internal returns (bytes32 key) {
        vm.prank(user);
        key = disco.submitDeposit(asset, 0, amount, address(0), user, address(0));
    }

    /// @dev deposit managed by `manager` on behalf of owner `user`.
    function _depositManaged(address user, address manager, bytes32 asset, uint256 amount)
        internal
        returns (bytes32 key)
    {
        vm.prank(user);
        key = disco.submitDeposit(asset, 0, amount, address(0), manager, address(0));
    }

    function _commit() internal {
        // Age all deposits past COMMITMENT_PERIOD_S.
        vm.warp(block.timestamp + voting.COMMITMENT_PERIOD_S() + 1);
    }

    // -----------------------------------------------------------------
    // Guardrail (a): only time-committed deposits carry weight.
    // -----------------------------------------------------------------

    function test_a_freshDepositCarriesNoWeight() public {
        _deposit(ALICE, ATOM, 100e18);
        // Immediately after depositing, the stake is not yet committed.
        assertEq(voting.committedWeight(ALICE, ATOM), 0, "fresh deposit weight must be 0");

        vm.prank(ALICE);
        vm.expectRevert(abi.encodeWithSelector(DiscoCapVoting.NoCommittedStake.selector, ALICE, ATOM));
        voting.castVote(ATOM, 1000e18);

        // After the commitment period the same stake now counts.
        _commit();
        assertEq(voting.committedWeight(ALICE, ATOM), 100e18, "committed weight = raw VT");
        vm.prank(ALICE);
        voting.castVote(ATOM, 1000e18);
        (uint256 cap,,,,) = voting.voteOf(ATOM, ALICE);
        assertEq(cap, 1000e18);
    }

    function test_a_whaleDepositVoteExitCarriesNoWeight() public {
        // A committed small holder votes.
        _deposit(ALICE, ATOM, 100e18);
        _commit();
        vm.prank(ALICE);
        voting.castVote(ATOM, 1000e18);

        // A whale deposits fresh right before an apply — carries no weight and
        // cannot even cast a vote.
        _deposit(BOB, ATOM, 5_000_000e18);
        assertEq(voting.committedWeight(BOB, ATOM), 0, "fresh whale has no weight");
        vm.prank(BOB);
        vm.expectRevert(abi.encodeWithSelector(DiscoCapVoting.NoCommittedStake.selector, BOB, ATOM));
        voting.castVote(ATOM, 999_999e18);

        // Applied cap reflects ONLY the committed voter (genesis, no prior cap).
        uint256 applied = voting.applyCap(ATOM);
        assertEq(applied, 1000e18, "whale weight excluded");
    }

    function test_a_pendingUnstakeRemovesWeight() public {
        bytes32 key = _deposit(ALICE, ATOM, 100e18);
        _commit();
        assertEq(voting.committedWeight(ALICE, ATOM), 100e18);

        // Requesting an unstake reserves the VT → weight drops to zero.
        vm.prank(ALICE);
        disco.requestUnstake(key, 100e18);
        assertEq(voting.committedWeight(ALICE, ATOM), 0, "exiting stake confers no weight");
    }

    // -----------------------------------------------------------------
    // Guardrail (b): per-epoch cap-change rate limit + cadence.
    // -----------------------------------------------------------------

    function test_b_rateLimitClampsUpwardMove() public {
        _deposit(ALICE, ATOM, 100e18);
        _commit();
        cdp.seedCap(ATOM, 1000e18); // pre-existing cap

        vm.prank(ALICE);
        voting.castVote(ATOM, 100_000e18); // wildly above +20%

        uint256 applied = voting.applyCap(ATOM);
        // +20% of 1000e18 = 1200e18.
        assertEq(applied, 1200e18, "upward move clamped to +20%/epoch");
        assertEq(cdp.capOf(ATOM), 1200e18);
    }

    function test_b_rateLimitClampsDownwardMove() public {
        _deposit(ALICE, ATOM, 100e18);
        _commit();
        cdp.seedCap(ATOM, 1000e18);

        vm.prank(ALICE);
        voting.castVote(ATOM, 1e18); // far below -20%

        uint256 applied = voting.applyCap(ATOM);
        assertEq(applied, 800e18, "downward move clamped to -20%/epoch");
    }

    function test_b_epochCadenceEnforced() public {
        _deposit(ALICE, ATOM, 100e18);
        _commit();
        cdp.seedCap(ATOM, 1000e18);
        vm.prank(ALICE);
        voting.castVote(ATOM, 100_000e18);

        voting.applyCap(ATOM); // 1200e18
        // Second apply within the same epoch reverts.
        vm.expectRevert(
            abi.encodeWithSelector(
                DiscoCapVoting.EpochNotElapsed.selector, ATOM, block.timestamp + voting.EPOCH_S()
            )
        );
        voting.applyCap(ATOM);

        // After an epoch the cap can step again (+20% of 1200e18 = 1440e18).
        vm.warp(block.timestamp + voting.EPOCH_S());
        uint256 applied = voting.applyCap(ATOM);
        assertEq(applied, 1440e18, "second epoch steps again");
    }

    // -----------------------------------------------------------------
    // Guardrail (c): code-immutable global ceiling is never votable.
    // -----------------------------------------------------------------

    function test_c_votedValueCappedToCeiling() public {
        _deposit(ALICE, ATOM, 100e18);
        _commit();
        // Genesis (no prior cap) so the rate limit does not bind — isolates the
        // ceiling clamp. Vote above MAX_SUPPLY_CAP but under MAX_VOTE_PROPOSAL.
        uint256 aboveCeiling = MembraneConstants.MAX_SUPPLY_CAP * 5;
        vm.prank(ALICE);
        voting.castVote(ATOM, aboveCeiling);

        uint256 applied = voting.applyCap(ATOM);
        assertEq(applied, MembraneConstants.MAX_SUPPLY_CAP, "applied cap capped at immutable ceiling");
        assertEq(cdp.capOf(ATOM), MembraneConstants.MAX_SUPPLY_CAP);
    }

    function test_c_proposalOverflowGuardBound() public {
        _deposit(ALICE, ATOM, 100e18);
        _commit();
        uint256 tooBig = voting.MAX_VOTE_PROPOSAL() + 1;
        vm.prank(ALICE);
        vm.expectRevert(
            abi.encodeWithSelector(DiscoCapVoting.ProposalTooLarge.selector, tooBig, voting.MAX_VOTE_PROPOSAL())
        );
        voting.castVote(ATOM, tooBig);
    }

    // -----------------------------------------------------------------
    // Guardrail (d): HP-40 skin metric retrievable alongside the vote.
    // -----------------------------------------------------------------

    function test_d_skinPublishedAlongsideVote() public {
        // ALICE stakes 100 of her own capital and manages 300 of BOB's.
        _deposit(ALICE, ATOM, 100e18); // user==manager==ALICE (skin)
        _depositManaged(BOB, ALICE, ATOM, 300e18); // managed by ALICE, owned by BOB
        _commit();

        vm.prank(ALICE);
        voting.castVote(ATOM, 1000e18);

        (uint256 cap, uint256 weight, uint256 own, uint256 tvl, uint256 ratio) = voting.voteOf(ATOM, ALICE);
        assertEq(cap, 1000e18, "proposal readable");
        assertEq(weight, 100e18, "weight = ALICE's own committed VT");
        // Skin mirrors FrontendLens.managerSkin: own=100, managed TVL=400.
        (uint256 lensOwn, uint256 lensTvl, uint256 lensRatio) = lens.managerSkin(address(disco), ALICE);
        assertEq(own, lensOwn, "skin own matches lens");
        assertEq(tvl, lensTvl, "skin tvl matches lens");
        assertEq(ratio, lensRatio, "skin ratio matches lens");
        assertApproxEqAbs(ratio, 25e16, 1e12, "100/400 = 25% skin");
    }

    // -----------------------------------------------------------------
    // Happy path: deposit-weighted average (mirrors LTV averaging).
    // -----------------------------------------------------------------

    function test_happy_depositWeightedAverage() public {
        // Two committed depositors of different weight.
        _deposit(ALICE, ATOM, 100e18);
        _deposit(BOB, ATOM, 300e18);
        _commit();

        vm.prank(ALICE);
        voting.castVote(ATOM, 1000e18);
        vm.prank(BOB);
        voting.castVote(ATOM, 2000e18);

        // (100·1000 + 300·2000) / 400 = 1750.
        uint256 expected = (100e18 * 1000e18 + 300e18 * 2000e18) / (400e18);
        assertEq(voting.weightedAverage(ATOM), expected, "raw weighted average");
        assertEq(expected, 1750e18, "arithmetic check");

        // Genesis apply (no prior cap, under ceiling) pushes the exact average.
        uint256 applied = voting.applyCap(ATOM);
        assertEq(applied, 1750e18, "applied = deposit-weighted average");
        assertEq(cdp.capOf(ATOM), 1750e18);
    }

    function test_happy_recomputesAfterVoteChange() public {
        _deposit(ALICE, ATOM, 100e18);
        _deposit(BOB, ATOM, 300e18);
        _commit();
        vm.prank(ALICE);
        voting.castVote(ATOM, 1000e18);
        vm.prank(BOB);
        voting.castVote(ATOM, 2000e18);
        voting.applyCap(ATOM); // 1750e18

        // BOB clears his vote → only ALICE's proposal remains.
        vm.prank(BOB);
        voting.clearVote(ATOM);
        assertEq(voting.weightedAverage(ATOM), 1000e18, "only ALICE remains");

        // Next epoch: from prior 1750e18, target 1000e18 is a -43% move,
        // clamped to -20% = 1400e18.
        vm.warp(block.timestamp + voting.EPOCH_S());
        uint256 applied = voting.applyCap(ATOM);
        assertEq(applied, 1400e18, "clamped toward the lone remaining vote");
    }

    function test_apply_revertsWithNoLiveVotes() public {
        vm.expectRevert(abi.encodeWithSelector(DiscoCapVoting.NoLiveVotes.selector, ATOM));
        voting.applyCap(ATOM);
    }

    function test_constructor_rejectsZeroWiring() public {
        vm.expectRevert(DiscoCapVoting.ZeroAddress.selector);
        new DiscoCapVoting(address(0), address(cdp), address(lens));
        vm.expectRevert(DiscoCapVoting.ZeroAddress.selector);
        new DiscoCapVoting(address(disco), address(0), address(lens));
        vm.expectRevert(DiscoCapVoting.ZeroAddress.selector);
        new DiscoCapVoting(address(disco), address(cdp), address(0));
    }
}
