// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {LtvDisco} from "../../contracts/LtvDisco.sol";
import {MembraneToken} from "../../contracts/lib/Tokenfactory.sol";

/// @notice Test harness exposing the §14 quote-governance internals and
///         overriding `_voterStake` so resolution outcomes can be driven
///         directly. `oracleContract` is left unset (0) so `_adoptQuote` skips
///         the priceability/anchor cross-calls — the resolution LOGIC is what's
///         under test here (Oracle coupling is covered by Oracle tests).
contract QuoteGovHarness is LtvDisco {
    mapping(bytes32 => mapping(address => uint256)) public mockStake;

    constructor(address o, address g, IERC20 m, IERC20 c, Config memory cfg)
        LtvDisco(o, g, m, c, cfg)
    {}

    function _voterStake(bytes32 asset, address voter) internal view override returns (uint256) {
        return mockStake[asset][voter];
    }

    function setMockStake(bytes32 asset, address voter, uint256 s) external { mockStake[asset][voter] = s; }
    function setQuorum(bytes32 asset, uint256 total) external { assetTotalMbrn[asset] = total; }
    function openWindow(bytes32 asset, address quote) external { _maybeOpenQuoteWindow(asset, quote); }
    function seedQuote(bytes32 asset, address quote) external { _seedAllowedQuote(asset, quote); }

    function win(bytes32 asset)
        external view
        returns (address quote, uint64 deadline, bool open, uint256 base, uint256 add, uint256 sw, uint256 veto)
    {
        QuoteWindow storage w = _quoteWindow[asset];
        return (w.quote, w.deadline, w.open, w.quorumBase, w.addTotal, w.switchTotal, w.vetoTotal);
    }

    function quotes(bytes32 asset) external view returns (address[] memory) { return _allowedQuotes[asset]; }
}

contract QuoteGovernanceTest is Test {
    QuoteGovHarness internal d;
    address constant OWNER = address(0xA11CE);
    address constant GOV = address(0xB0B);
    address constant ALICE = address(0xA1);
    address constant BOB = address(0xB2);

    bytes32 constant ASSET = bytes32("ATOM");
    address constant USDC = address(0x5DC);
    address constant CDT = address(0xCD7);

    function setUp() public {
        MembraneToken mbrn = new MembraneToken("MBRN", "MBRN", OWNER);
        MembraneToken cdt = new MembraneToken("CDT", "CDT", OWNER);
        LtvDisco.Config memory cfg = LtvDisco.Config({
            minimumDeposit: 1e18, unstakingPeriod: 14 days, unstakeExecutionWindow: 2 days,
            ltvSwitchingPeriod: 14 days, ltvSwitchingExecutionWindow: 2 days,
            managerFeeChangePeriod: 14 days, managerFeeChangeExecutionWindow: 2 days,
            affiliateFee: 1e16, maxManagementFee: 25e16
        });
        d = new QuoteGovHarness(OWNER, GOV, IERC20(address(mbrn)), IERC20(address(cdt)), cfg);

        // Asset already prices in USDC; CDT is the candidate new quote.
        d.seedQuote(ASSET, USDC);
        d.setQuorum(ASSET, 100e18); // quorumBase snapshot
        d.setMockStake(ASSET, ALICE, 100e18);
        d.setMockStake(ASSET, BOB, 100e18);
    }

    function _open() internal { d.openWindow(ASSET, CDT); }

    function _vote(address who, uint256 a, uint256 s, uint256 v) internal {
        vm.prank(who);
        d.voteQuoteSwitch(ASSET, a, s, v);
    }

    function test_Open_SnapshotsQuorumAndDeadline() public {
        _open();
        (address q, uint64 dl, bool open, uint256 base,,,) = d.win(ASSET);
        assertEq(q, CDT);
        assertTrue(open);
        assertEq(base, 100e18);
        assertEq(dl, uint64(block.timestamp + 14 days));
    }

    function test_Veto_AtTenPct_RejectsEarly_AllowedQuotesUnchanged() public {
        _open();
        _vote(ALICE, 0, 0, 10e18); // exactly 10% of 100
        // veto crossed ⇒ resolvable BEFORE the deadline (early resolution).
        vm.expectEmit(true, true, false, true);
        emit LtvDisco.QuoteWindowResolved(ASSET, CDT, "VETO");
        d.resolveQuoteWindow(ASSET);
        address[] memory qs = d.quotes(ASSET);
        assertEq(qs.length, 1);
        assertEq(qs[0], USDC); // unchanged
    }

    function test_Switch_AtThirtyThreePct_BecomesSoleQuote() public {
        _open();
        _vote(ALICE, 0, 33e18, 0); // 33% switch, no veto
        vm.warp(block.timestamp + 14 days + 1);
        vm.expectEmit(true, true, false, true);
        emit LtvDisco.QuoteWindowResolved(ASSET, CDT, "SWITCH");
        d.resolveQuoteWindow(ASSET);
        address[] memory qs = d.quotes(ASSET);
        assertEq(qs.length, 1);
        assertEq(qs[0], CDT); // USDC replaced
    }

    function test_Add_AtThirtyThreePct_Coexists() public {
        _open();
        _vote(ALICE, 33e18, 0, 0); // 33% add, switch below 33%
        vm.warp(block.timestamp + 14 days + 1);
        d.resolveQuoteWindow(ASSET);
        address[] memory qs = d.quotes(ASSET);
        assertEq(qs.length, 2);
        assertEq(qs[0], USDC);
        assertEq(qs[1], CDT); // both allowed
    }

    function test_NotAdopted_WhenNeitherThresholdMet() public {
        _open();
        _vote(ALICE, 20e18, 20e18, 5e18); // add/switch < 33%, veto < 10%
        vm.warp(block.timestamp + 14 days + 1);
        vm.expectEmit(true, true, false, true);
        emit LtvDisco.QuoteWindowResolved(ASSET, CDT, "NOT_ADOPTED");
        d.resolveQuoteWindow(ASSET);
        assertEq(d.quotes(ASSET).length, 1); // unchanged
    }

    function test_VoteBoth_SwitchPrecedesAdd() public {
        _open();
        _vote(ALICE, 40e18, 40e18, 0); // both add & switch clear 33% (non-exclusive)
        vm.warp(block.timestamp + 14 days + 1);
        d.resolveQuoteWindow(ASSET);
        address[] memory qs = d.quotes(ASSET);
        assertEq(qs.length, 1);
        assertEq(qs[0], CDT); // SWITCH wins precedence
    }

    function test_Veto_OverridesMajoritySwitch() public {
        _open();
        _vote(ALICE, 0, 60e18, 0); // 60% switch
        _vote(BOB, 0, 0, 10e18); // but 10% veto blocks it
        d.resolveQuoteWindow(ASSET); // early (veto crossed)
        (,, bool open,,,,) = d.win(ASSET);
        assertFalse(open);
        assertEq(d.quotes(ASSET)[0], USDC); // not switched — vetoed
    }

    function test_ReVote_ReplacesWeight_NotAccumulates() public {
        _open();
        _vote(ALICE, 10e18, 0, 0);
        _vote(ALICE, 20e18, 0, 0); // replace, not add
        (,,,, uint256 add,,) = d.win(ASSET);
        assertEq(add, 20e18); // 20, not 30
    }

    function test_Vote_ExceedingStake_Reverts() public {
        _open();
        vm.prank(ALICE);
        vm.expectRevert(abi.encodeWithSelector(LtvDisco.QuoteVoteExceedsStake.selector, 101e18, 100e18));
        d.voteQuoteSwitch(ASSET, 101e18, 0, 0);
    }

    function test_Resolve_BeforeDeadline_NoVeto_Reverts() public {
        _open();
        _vote(ALICE, 33e18, 0, 0);
        vm.expectRevert(abi.encodeWithSelector(LtvDisco.QuoteWindowNotResolvable.selector, ASSET));
        d.resolveQuoteWindow(ASSET);
    }

    function test_OneWindowPerAsset() public {
        _open();
        d.openWindow(ASSET, address(0xBEEF)); // second open is a no-op
        (address q,,,,,,) = d.win(ASSET);
        assertEq(q, CDT); // still the first window
    }
}
