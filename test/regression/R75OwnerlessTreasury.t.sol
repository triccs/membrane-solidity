// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IPositionCustody, PositionCustody} from "../../contracts/lib/PositionCustody.sol";
import {ProtocolTreasury} from "../../contracts/ProtocolTreasury.sol";
import {UsdcBlacklistAuctionBase} from "../UsdcBlacklistAuction.t.sol";

/// @dev A claim module with no logic. It only has to be a contract.
contract R75Sink {}

/// @title  R75_OwnerlessTreasury
/// @notice Owner ruling 2026-11-19 (board Q94, defect R75): "the Treasury
///         address should be created at deploy since no one owns it."
///
///         The REAL Cdp, Auction and PositionCustody clone. A USDC position is
///         frozen by the issuer, its blacklist auction ends unsold, and the
///         Cdp routes the debt to bad debt and detaches the clone to the
///         treasury. The treasury is the REAL `ProtocolTreasury`.
///
///         What these tests pin:
///           - the Cdp's own route lands the clone on the ownerless treasury;
///           - with no sink attached nobody can move the tokens. Not the Cdp
///             owner, not a stranger, not through the treasury;
///           - the sink is attached once, only by the Cdp's current owner,
///             and never after the Cdp is renounced;
///           - once a sink exists anyone can claim, and the tokens go to the
///             sink and nowhere else.
///         Every money assertion is a USDC balance delta.
contract R75OwnerlessTreasuryTest is UsdcBlacklistAuctionBase {
    ProtocolTreasury internal treasury;

    /// @dev Route one frozen 100-USDC position to bad debt. The issuer then
    ///      lifts the freeze. Returns the detached clone.
    function _detachedUnfrozenClone() internal returns (address clone) {
        treasury = new ProtocolTreasury(address(cdp));
        vm.prank(OWNER);
        cdp.setProtocolTreasury(address(treasury));

        uint256 pid;
        (pid, clone) = _openUsdcPosition(ALICE, 100e18, true);
        vm.prank(ALICE);
        cdp.increaseDebt(pid, USDC, 50e18);
        usdc.blacklist(clone);
        auction.startBlacklistAuction(pid);
        vm.warp(block.timestamp + auction.blacklistAuctionDuration() + 1);
        auction.concludeUnsoldBlacklistAuction(pid);

        assertEq(IPositionCustody(clone).owner(), address(treasury), "the Cdp detached the clone to the treasury");
        assertTrue(IPositionCustody(clone).detached(), "the clone is detached");
        assertEq(usdc.balanceOf(clone), 100e18, "the frozen USDC is still in the clone");
        usdc.unBlacklist(clone);
    }

    /// The state of this commit: the clone is held, and nobody can take it.
    function test_R75_noSink_nobodyCanMoveTheTokens() public {
        address clone = _detachedUnfrozenClone();
        assertEq(treasury.sink(), address(0), "no sink at deploy");

        // Through the treasury: refused, for anyone.
        vm.prank(GRIEFER);
        vm.expectRevert(ProtocolTreasury.SinkUnset.selector);
        treasury.claim(clone, address(usdc));
        vm.prank(OWNER);
        vm.expectRevert(ProtocolTreasury.SinkUnset.selector);
        treasury.claim(clone, address(usdc));
        vm.expectRevert(ProtocolTreasury.SinkUnset.selector);
        treasury.sweep(address(usdc));

        // Around the treasury: the clone obeys only its owner, the treasury.
        vm.prank(GRIEFER);
        vm.expectRevert(PositionCustody.NotOwner.selector);
        IPositionCustody(clone).claim(address(usdc), GRIEFER, 100e18);
        vm.prank(OWNER);
        vm.expectRevert(PositionCustody.NotOwner.selector);
        IPositionCustody(clone).claim(address(usdc), OWNER, 100e18);
        // The Cdp lost its control at the detach.
        vm.prank(address(cdp));
        vm.expectRevert(PositionCustody.AlreadyDetached.selector);
        IPositionCustody(clone).pushOut(address(usdc), address(cdp), 100e18);

        assertEq(usdc.balanceOf(clone), 100e18, "nothing moved");
    }

    /// The seam: one sink, set once, by the Cdp's current owner only.
    function test_R75_sink_isSetOnce_byTheCdpOwnerOnly() public {
        _detachedUnfrozenClone();
        address sink = address(new R75Sink());

        vm.prank(GRIEFER);
        vm.expectRevert(ProtocolTreasury.NotCdpOwner.selector);
        treasury.setSink(sink);
        vm.prank(GOV);
        vm.expectRevert(ProtocolTreasury.NotCdpOwner.selector);
        treasury.setSink(sink);

        // A person's account is refused even from the Cdp owner.
        vm.prank(OWNER);
        vm.expectRevert(ProtocolTreasury.SinkNotAContract.selector);
        treasury.setSink(address(0xBEEF));
        vm.prank(OWNER);
        vm.expectRevert(ProtocolTreasury.ZeroAddress.selector);
        treasury.setSink(address(0));

        vm.prank(OWNER);
        treasury.setSink(sink);
        assertEq(treasury.sink(), sink, "sink attached");

        address other = address(new R75Sink());
        vm.prank(OWNER);
        vm.expectRevert(ProtocolTreasury.SinkAlreadySet.selector);
        treasury.setSink(other);
        assertEq(treasury.sink(), sink, "the sink cannot be changed");
    }

    /// After the launch renounce the Cdp has no owner, so nobody can attach a
    /// sink. Attacker direction: anyone who could attach a sink after launch
    /// would own every clone the treasury ever receives.
    function test_R75_afterRenounce_nobodyCanAttachASink() public {
        address clone = _detachedUnfrozenClone();
        vm.prank(OWNER);
        cdp.renounceOwnership();
        assertEq(cdp.owner(), address(0), "the Cdp is renounced");
        assertEq(cdp.protocolTreasury(), address(treasury), "the treasury slot survives the renounce");

        address sink = address(new R75Sink());
        address[4] memory callers = [OWNER, GOV, GRIEFER, address(0)];
        for (uint256 i = 0; i < callers.length; ++i) {
            vm.prank(callers[i]);
            vm.expectRevert(ProtocolTreasury.NotCdpOwner.selector);
            treasury.setSink(sink);
        }
        vm.expectRevert(ProtocolTreasury.SinkUnset.selector);
        treasury.claim(clone, address(usdc));
        assertEq(usdc.balanceOf(clone), 100e18, "the tokens stay in the clone");
    }

    /// With a sink: anyone claims, and the tokens can only go to the sink.
    function test_R75_withSink_anyoneClaims_andNobodyRedirects() public {
        address clone = _detachedUnfrozenClone();
        address sink = address(new R75Sink());
        vm.prank(OWNER);
        treasury.setSink(sink);

        // A stranger still cannot take the tokens from the clone directly.
        vm.prank(GRIEFER);
        vm.expectRevert(PositionCustody.NotOwner.selector);
        IPositionCustody(clone).claim(address(usdc), GRIEFER, 100e18);

        // The stranger calls the permissionless claim. It has no destination.
        uint256 sinkBefore = usdc.balanceOf(sink);
        vm.prank(GRIEFER);
        uint256 sent = treasury.claim(clone, address(usdc));
        assertEq(sent, 100e18, "the whole balance was claimed");
        assertEq(usdc.balanceOf(sink) - sinkBefore, 100e18, "the sink received the USDC");
        assertEq(usdc.balanceOf(GRIEFER), 0, "the caller received nothing");
        assertEq(usdc.balanceOf(address(treasury)), 0, "the treasury keeps nothing");
        assertEq(usdc.balanceOf(clone), 0, "the clone is empty");

        // Tokens sent to the treasury itself take the same road.
        usdc.mint(address(treasury), 7e18);
        vm.prank(GRIEFER);
        treasury.sweep(address(usdc));
        assertEq(usdc.balanceOf(sink) - sinkBefore, 107e18, "swept to the sink");
        assertEq(usdc.balanceOf(GRIEFER), 0, "the caller received nothing");
    }

    /// While the issuer still has the clone frozen the claim fails and nothing
    /// is lost. It works after the freeze is lifted.
    function test_R75_claimWhileStillFrozen_reverts_thenWorks() public {
        address clone = _detachedUnfrozenClone();
        address sink = address(new R75Sink());
        vm.prank(OWNER);
        treasury.setSink(sink);

        usdc.blacklist(clone);
        vm.expectRevert();
        treasury.claim(clone, address(usdc));
        assertEq(usdc.balanceOf(clone), 100e18, "still in the clone");

        usdc.unBlacklist(clone);
        treasury.claim(clone, address(usdc));
        assertEq(usdc.balanceOf(sink), 100e18, "claimed after the freeze was lifted");
    }
}
