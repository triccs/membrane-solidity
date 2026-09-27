// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {CommunityBase} from "./CommunityCampaign.t.sol";
import {WorldRegistry} from "../src/WorldRegistry.sol";
import {CommunityCampaign} from "../src/CommunityCampaign.sol";
import {InvertedGhost, IIGRegistry, IIGPublisher, IIGTracks, IIGPetNFT, IIGBuds} from "../src/InvertedGhost.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

abstract contract IGBase is CommunityBase {
    uint256 constant FEE = 5e18;        // 5 CDT per bud
    uint16 constant OWNER_BPS = 2_000;  // 20% of each bud fee to the poster
    uint8 constant TIME_BAR = 0;
    uint8 constant SCRIPTED = 1;
    uint8 constant BRAIN = 2;
    uint8 constant FEE_CDT = 0;
    uint8 constant FEE_BYTES = 1;
    uint256 trialT;
    uint32 open;

    function setUp() public virtual override {
        super.setUp();
        trialT = _publish(carol, 20);
        vm.prank(carol);
        // TIME_BAR ghost = the world's Trial bar: mean finish steps*10 <= 400
        // (a raised bud clears it — CommunityCampaignTest measured 361 — an
        // untrained bud DNFs at the 100 sentinel -> 1000).
        open = reg.registerOpenWorld(trialT, 400, 100, 60, "Carol's Boss");
    }

    function _spec(uint8 kind) internal pure returns (InvertedGhost.GhostSpec memory s) {
        s.kind = kind;
    }

    function _terms(uint8 asset, uint256 fee, uint16 ownerBps) internal pure returns (InvertedGhost.Terms memory t) {
        t.feeAsset = asset;
        t.feeAmount = fee;
        t.ownerFeeBps = ownerBps;
        t.scoredAttempts = 3; // DEFAULT_SCORED_ATTEMPTS
    }

    function _post(uint8 asset, uint256 fee, uint16 ownerBps) internal {
        vm.prank(carol);
        ig.postChallenge(open, _spec(TIME_BAR), _terms(asset, fee, ownerBps));
    }

    function _entry(address who, uint256 flipIdx) internal returns (uint32 entry) {
        uint256 r = _publish(who, flipIdx);
        vm.prank(who);
        entry = reg.registerEntryWorld(open, _one(r), "curriculum");
    }

    /// commit -> roll past the recorded seed block -> settle.
    function _ghostTrial(address who, uint32 world, uint8 slot) internal returns (uint32 wins, bool certified) {
        vm.prank(who);
        cc.commitGhostTrial(world, slot);
        (,, uint64 tb,,) = cc.budDetail(who, world, slot);
        vm.roll(uint256(tb) + 1); // roll off the recorded target, not a re-read block.number
        bool settled;
        (settled, wins,, certified) = cc.settleGhostTrial(who, world, slot);
        assertTrue(settled);
    }

    function _rungOf(uint32 world) internal view returns (uint256) {
        (, uint256[] memory rungs,,,,,,) = reg.worldSpec(world);
        return rungs[0];
    }

    function _pot() internal view returns (uint256 pot) {
        (,,,,,,, pot,,,,) = ig.challengeInfo(open);
    }

    function _winner() internal view returns (uint32 entry, address player) {
        (,,,,,,,, entry, player,,) = ig.challengeInfo(open);
    }
}

contract InvertedGhostTest is IGBase {
    /// TIME_BAR challenge, CDT bud-fee pot with a 20% owner fee -> two entrants
    /// submit curricula -> a fresh bud certifies via entry A -> A wins, pot paid
    /// 50/50, poster pulls the owner fee; leaderboard; after the win entries are
    /// free ordinary worlds.
    function test_ig_end_to_end() public {
        _post(FEE_CDT, FEE, OWNER_BPS);
        _checkTerms();

        uint32 entryA = _entry(alice, 0);  // QMGOO verbatim
        uint32 entryB = _entry(dave, 21);  // a different variant
        ig.enroll(entryA);
        ig.enroll(entryB);

        uint256 pet = _pet(bob, _publish(bob, 22), 64);
        bytes32 petBefore = _brainHash(pet);
        uint256 bob0 = cdt.balanceOf(bob);
        vm.prank(bob);
        cc.budFromPet(entryA, 0, pet, 4242);
        assertEq(bob0 - cdt.balanceOf(bob), FEE, "bud fee pulled");
        {
            uint256 pet2 = _pet(dave, _publish(dave, 23), 64);
            vm.prank(dave);
            cc.budFromPet(entryB, 0, pet2, 77);
        }
        uint256 ownerCut = FEE * OWNER_BPS / 10_000;
        assertEq(_pot(), 2 * (FEE - ownerCut), "pot = fees net of the owner fee");
        assertEq(ig.owed(open, carol), 2 * ownerCut, "owner fee accrues (pull)");
        assertEq(cdt.balanceOf(address(ig)), 2 * FEE);

        _train(bob, entryA, 0, 96);
        {
            (uint32 wins, bool cert) = _ghostTrial(bob, entryA, 0);
            emit log_named_uint("entry A races under the bar /8", wins);
            assertTrue(cert, "raised bud beats the TIME_BAR ghost");
            (uint32 we, address wp) = _winner();
            assertEq(we, entryA, "first lineage to certify wins");
            assertEq(wp, bob);
            assertFalse(ig.isLive(open), "a won challenge is closed");
        }
        _checkPayout(FEE - ownerCut, ownerCut);

        // closed challenge: entries are ordinary FREE community worlds
        {
            uint256 pet3 = petNFT.mint(alice);
            uint256 a0 = cdt.balanceOf(alice);
            vm.prank(alice);
            cc.budFromPet(entryA, 4, pet3, 5);
            assertEq(cdt.balanceOf(alice), a0, "no fee after the win");
        }
        _checkLeaderboards(entryA, entryB);

        // THE SAFETY INVARIANT: the parent pet brain was never written
        assertEq(_brainHash(pet), petBefore, "parent pet brain unchanged");
    }

    function _checkTerms() internal view {
        (bool posted, address poster, uint8 kind, uint16 par, address ft, uint256 fa, uint16 ob,,,,,) =
            ig.challengeInfo(open);
        assertTrue(posted);
        assertEq(poster, carol);
        assertEq(kind, TIME_BAR);
        assertGt(par, 0, "trial BFS par recorded as the TIME_BAR reference");
        assertEq(ft, address(cdt));
        assertEq(fa, FEE);
        assertEq(ob, OWNER_BPS);
        assertTrue(ig.isLive(open));
    }

    function _checkPayout(uint256 half, uint256 ownerCut) internal {
        assertEq(ig.owed(open, alice), half, "curriculum author half");
        assertEq(ig.owed(open, bob), half, "certifying player half");
        uint256 a0 = cdt.balanceOf(alice);
        uint256 c0 = cdt.balanceOf(carol);
        vm.prank(alice);
        ig.claim(open);
        vm.prank(bob);
        ig.claim(open);
        vm.prank(carol);
        ig.claim(open);
        assertEq(cdt.balanceOf(alice) - a0, half);
        assertEq(cdt.balanceOf(carol) - c0, 2 * ownerCut, "poster pulled the owner fee");
        assertEq(cdt.balanceOf(address(ig)), 0, "everything paid out; no protocol rake");
        vm.prank(bob);
        vm.expectRevert(InvertedGhost.NothingToClaim.selector);
        ig.claim(open);
    }

    /// A second entry certifies later with FEWER races on its certifying bud —
    /// but a second (abandoned) bud in entry B burned 32 more races, so the two
    /// leaderboard filters disagree (they measure different skills).
    function _checkLeaderboards(uint32 entryA, uint32 entryB) internal {
        uint256 pet4 = petNFT.mint(dave);
        vm.prank(dave);
        cc.budFromPet(entryB, 1, pet4, 78);
        _train(dave, entryB, 1, 32);
        _train(dave, entryB, 0, 80);
        (, bool cert2) = _ghostTrial(dave, entryB, 0);
        assertTrue(cert2, "entry B certifies too");
        assertEq(ig.certCount(open), 2);
        (bool found, uint32 fe, address fp, uint32 fr) = ig.fewestRaces(open);
        assertTrue(found);
        assertEq(fe, entryB);
        assertEq(fp, dave);
        assertEq(fr, 80, "filter A (per certifying bud): entry B's 80");
        (found, fe, fp, fr) = ig.fewestEntryRaces(open);
        assertTrue(found);
        assertEq(fe, entryA, "filter B (cumulative per entry): entry A's 96 beats B's 112");
        assertEq(fr, 96);
        assertEq(cc.worldTrainingRaces(entryB), 112);
        (uint32 we,) = _winner();
        assertEq(we, entryA, "winner is irreversible");
        assertEq(ig.owed(open, dave), 0);
    }

    /// BYTES is the other allowed fee asset (same pull/escrow path: Bytes.sol has
    /// allowance-checked transferFrom for any spender).
    function test_bytes_fee_asset() public {
        _post(FEE_BYTES, 100, 5_000);
        uint32 entryA = _entry(alice, 0);
        ig.enroll(entryA);
        uint256 p = petNFT.mint(bob);
        uint256 b0 = bytesTok.balanceOf(bob);
        vm.prank(bob);
        cc.budFromPet(entryA, 0, p, 1);
        assertEq(b0 - bytesTok.balanceOf(bob), 100);
        assertEq(bytesTok.balanceOf(address(ig)), 100);
        assertEq(_pot(), 50);
        assertEq(ig.owed(open, carol), 50, "max owner fee = 50%");
        vm.prank(address(cc));
        ig.onCertified(entryA, bob, 0, 10, 10, 1, true);
        assertEq(ig.owed(open, alice), 25);
        assertEq(ig.owed(open, bob), 25);
        vm.prank(bob);
        ig.claim(open);
        assertEq(bytesTok.balanceOf(bob), b0 - 100 + 25);
    }

    /// Curriculum author == certifying player -> 100% of the pot.
    function test_same_address_takes_whole_pot() public {
        _post(FEE_CDT, FEE, 0);
        uint32 entryA = _entry(alice, 0);
        ig.enroll(entryA);
        uint256 p1 = petNFT.mint(bob);
        uint256 p2 = petNFT.mint(dave);
        vm.prank(bob);
        cc.budFromPet(entryA, 0, p1, 1);
        vm.prank(dave);
        cc.budFromPet(entryA, 0, p2, 2);
        assertEq(_pot(), 2 * FEE);
        vm.prank(address(cc));
        ig.onCertified(entryA, alice, 0, 10, 10, 1, true);
        assertEq(ig.owed(open, alice), 2 * FEE, "author + player halves to one address");
        uint256 a0 = cdt.balanceOf(alice);
        vm.prank(alice);
        ig.claim(open);
        assertEq(cdt.balanceOf(alice) - a0, 2 * FEE);
    }

    /// Owner ruling: the poster MAY enter their own challenge — and as winner +
    /// owner they pull pot share and owner fee through the one ledger.
    function test_poster_may_enter() public {
        _post(FEE_CDT, FEE, OWNER_BPS);
        uint32 own = _entry(carol, 22);
        ig.enroll(own);
        uint256 p = petNFT.mint(bob);
        vm.prank(bob);
        cc.budFromPet(own, 0, p, 1);
        vm.prank(address(cc));
        ig.onCertified(own, carol, 0, 5, 5, 1, true);
        (uint32 we, address wp) = _winner();
        assertEq(we, own);
        assertEq(wp, carol);
        assertEq(ig.owed(open, carol), FEE, "owner fee + whole pot = the full bud fee");
    }

    /// NO deadline (owner ruling): the pot runs until someone wins — a year
    /// later buds still fund it and a certification still scores and wins.
    function test_no_deadline_pot_persists() public {
        _post(FEE_CDT, FEE, 0);
        uint32 entryA = _entry(alice, 0);
        ig.enroll(entryA);
        uint256 p = petNFT.mint(bob);
        vm.prank(bob);
        cc.budFromPet(entryA, 0, p, 1);
        vm.warp(1_800_000_000 + 365 days);
        assertTrue(ig.isLive(open));
        uint32 lateEntry = _entry(dave, 21);
        ig.enroll(lateEntry); // enrolment never closes
        vm.prank(bob);
        cc.budFromPet(entryA, 1, p, 2);
        assertEq(_pot(), 2 * FEE);
        vm.prank(address(cc));
        ig.onCertified(lateEntry, dave, 0, 7, 7, 1, true);
        (uint32 we,) = _winner();
        assertEq(we, lateEntry);
        assertEq(ig.owed(open, dave), 2 * FEE, "author+player dave takes the pot");
    }

    /// The scored-attempt cap is a PER-IG term: 0 = unlimited.
    function test_scored_attempts_per_ig() public {
        InvertedGhost.Terms memory t = _terms(FEE_CDT, 0, 0);
        t.scoredAttempts = 0;
        vm.prank(carol);
        ig.postChallenge(open, _spec(TIME_BAR), t);
        assertEq(ig.scoredAttemptsOf(open), 0);
        uint32 entryA = _entry(alice, 0);
        ig.enroll(entryA);
        vm.prank(address(cc));
        ig.onCertified(entryA, bob, 0, 5, 5, 50, true); // 50th attempt still scores
        assertEq(ig.certCount(open), 1);
    }

    /// Free IG (amount 0): budding into its enrolled entries costs nothing.
    function test_free_ig() public {
        _post(FEE_CDT, 0, OWNER_BPS);
        uint32 entryA = _entry(alice, 0);
        ig.enroll(entryA);
        uint256 p = petNFT.mint(bob);
        uint256 c0 = cdt.balanceOf(bob);
        vm.prank(bob);
        cc.budFromPet(entryA, 0, p, 1);
        assertEq(cdt.balanceOf(bob), c0, "no fee");
        assertEq(_pot(), 0);
        assertEq(ig.owed(open, carol), 0);
    }

    function test_post_guards() public {
        vm.prank(bob);
        vm.expectRevert(InvertedGhost.NotCreator.selector);
        ig.postChallenge(open, _spec(TIME_BAR), _terms(FEE_CDT, 0, 0));
        // fee asset: CDT or BYTES only — any other choice is rejected
        vm.prank(carol);
        vm.expectRevert(abi.encodeWithSelector(InvertedGhost.BadFeeAsset.selector, uint8(2)));
        ig.postChallenge(open, _spec(TIME_BAR), _terms(2, FEE, 0));
        // owner fee: no cap below 100% (owner ruling) — only > 100% reverts
        vm.prank(carol);
        vm.expectRevert(abi.encodeWithSelector(InvertedGhost.OwnerFeeTooHigh.selector, uint256(10_001)));
        ig.postChallenge(open, _spec(TIME_BAR), _terms(FEE_CDT, FEE, 10_001));
        // SCRIPTED awaits engine support
        vm.prank(carol);
        vm.expectRevert(abi.encodeWithSelector(InvertedGhost.GhostKindDisabled.selector, SCRIPTED));
        ig.postChallenge(open, _spec(SCRIPTED), _terms(FEE_CDT, 0, 0));
        vm.prank(carol);
        vm.expectRevert(abi.encodeWithSelector(InvertedGhost.GhostKindDisabled.selector, uint8(7)));
        ig.postChallenge(open, _spec(7), _terms(FEE_CDT, 0, 0));

        // a normal world cannot carry a challenge
        uint256 r = _publish(carol, 21);
        uint256 t2 = _publish(carol, 22);
        vm.prank(carol);
        uint32 normal = reg.registerWorld(_one(r), t2, 400, 100, 60, "normal");
        vm.prank(carol);
        vm.expectRevert(InvertedGhost.NotOpenWorld.selector);
        ig.postChallenge(normal, _spec(TIME_BAR), _terms(FEE_CDT, 0, 0));

        // on-chain SANITY BAND for the bar (QMGOO: par 10, vmax 1, so bar in [100, dnf*10))
        vm.warp(1_800_000_000 + 1 days); // fresh Workshop daily publish cap (5/day)
        uint256 t3 = _publish(carol, 23);
        uint256 t4 = _publish(carol, 97);
        uint256 t5 = _publish(carol, 110);
        vm.startPrank(carol);
        uint32 tooEasy = reg.registerOpenWorld(t3, 1000, 100, 60, "all-DNF passes");
        uint32 impossible = reg.registerOpenWorld(t4, 99, 100, 60, "faster than physics");
        uint32 badDnf = reg.registerOpenWorld(t5, 100, 10, 60, "finish worse than DNF");
        vm.expectRevert(abi.encodeWithSelector(InvertedGhost.InsaneBar.selector, uint32(1000), uint16(100), uint16(10)));
        ig.postChallenge(tooEasy, _spec(TIME_BAR), _terms(FEE_CDT, 0, 0));
        vm.expectRevert(abi.encodeWithSelector(InvertedGhost.InsaneBar.selector, uint32(99), uint16(100), uint16(10)));
        ig.postChallenge(impossible, _spec(TIME_BAR), _terms(FEE_CDT, 0, 0));
        vm.expectRevert(abi.encodeWithSelector(InvertedGhost.InsaneBar.selector, uint32(100), uint16(10), uint16(10)));
        ig.postChallenge(badDnf, _spec(TIME_BAR), _terms(FEE_CDT, 0, 0));
        vm.stopPrank();
        // boundary: bar == par*10/vmax is legal (the hardest physically possible)
        uint256 t6 = _publish(carol, 123);
        vm.prank(carol);
        uint32 edge = reg.registerOpenWorld(t6, 100, 100, 60, "par-perfect");
        vm.prank(carol);
        ig.postChallenge(edge, _spec(TIME_BAR), _terms(FEE_CDT, 0, 0));

        // owner fee of exactly 100% is legal
        uint256 t7 = _publish(carol, 136);
        vm.prank(carol);
        uint32 greedy = reg.registerOpenWorld(t7, 400, 100, 60, "100% owner");
        vm.prank(carol);
        ig.postChallenge(greedy, _spec(TIME_BAR), _terms(FEE_CDT, FEE, 10_000));

        // terms are immutable: no re-post (and no setter exists)
        _post(FEE_CDT, FEE, OWNER_BPS);
        vm.prank(carol);
        vm.expectRevert(InvertedGhost.AlreadyPosted.selector);
        ig.postChallenge(open, _spec(TIME_BAR), _terms(FEE_CDT, 0, 0));
    }

    /// The documented exploit guards.
    function test_exploit_guards() public {
        _post(FEE_CDT, FEE, 0);

        // (1) training on the exact trial track: id-level registry rule
        vm.prank(alice);
        vm.expectRevert(WorldRegistry.TrialInRungs.selector);
        reg.registerEntryWorld(open, _one(trialT), "cheat");

        // (1b) ... and a byte-identical REPUBLISHED copy of the trial at enrolment
        uint32 trialCopy = _entry(alice, 20);
        vm.expectRevert(abi.encodeWithSelector(InvertedGhost.TrialCopy.selector, _rungOf(trialCopy)));
        ig.enroll(trialCopy);

        // (2) reusing another entrant's track ids: Workshop publisherOf gate
        uint32 entryA = _entry(alice, 0);
        uint256 aRung = _rungOf(entryA);
        vm.prank(dave);
        vm.expectRevert(abi.encodeWithSelector(WorldRegistry.NotPublisher.selector, aRung));
        reg.registerEntryWorld(open, _one(aRung), "stolen ids");

        // (3) copying another entry's tracks by republishing the same content
        ig.enroll(entryA);
        // absolute warps: via_ir may CSE TIMESTAMP reads across vm.warp (DEV-NOTES flakes)
        vm.warp(1_800_000_100);
        uint32 copyB = _entry(dave, 0);
        vm.expectRevert(abi.encodeWithSelector(InvertedGhost.CopiedRung.selector, _rungOf(copyB)));
        ig.enroll(copyB);

        // (3b) front-run: a copier enrolls FIRST, the original author later ->
        // the copier is disqualified: never scores, and stops taking IG fees
        uint256 origRung = _publish(alice, 21);
        vm.warp(1_800_000_200);
        uint32 copier = _entry(dave, 21);
        ig.enroll(copier);
        vm.prank(alice);
        uint32 orig = reg.registerEntryWorld(open, _one(origRung), "original");
        ig.enroll(orig);
        assertTrue(ig.copied(copier), "copier disqualified");
        vm.prank(address(cc));
        ig.onCertified(copier, bob, 0, 5, 5, 1, true);
        assertEq(ig.certCount(open), 0, "copied entry never scores");
        uint256 p = petNFT.mint(bob);
        uint256 pot0 = _pot();
        uint256 c0 = cdt.balanceOf(bob);
        vm.prank(bob);
        cc.budFromPet(copier, 0, p, 1);
        assertEq(_pot(), pot0, "disqualified entry charges no IG fee");
        assertEq(cdt.balanceOf(bob), c0);

        // (4) an UN-enrolled entry is an ordinary free world and cannot score
        uint32 loose = _entry(dave, 97);
        vm.prank(bob);
        cc.budFromPet(loose, 0, p, 1);
        assertEq(cdt.balanceOf(bob), c0);
        vm.prank(address(cc));
        ig.onCertified(loose, bob, 0, 5, 5, 1, true);
        assertEq(ig.certCount(open), 0);

        // (5) eligibility: not rooted from a pet / past the scored-attempt window
        vm.startPrank(address(cc));
        ig.onCertified(entryA, bob, 0, 5, 5, 1, false);
        ig.onCertified(entryA, bob, 0, 5, 5, 4, true); // this IG's scoredAttempts == 3
        assertEq(ig.certCount(open), 0);
        ig.onCertified(entryA, bob, 0, 5, 5, 3, true);
        vm.stopPrank();
        assertEq(ig.certCount(open), 1);

        // (6) only CommunityCampaign may report certifications / charge bud fees
        vm.startPrank(bob);
        vm.expectRevert(InvertedGhost.NotCampaign.selector);
        ig.onCertified(entryA, bob, 0, 0, 0, 1, true);
        vm.expectRevert(InvertedGhost.NotCampaign.selector);
        ig.onBud(entryA, alice); // cannot pull a victim's approved fee
        vm.stopPrank();

        // (7) not an entry world / double enrolment
        vm.expectRevert(InvertedGhost.NotEntryWorld.selector);
        ig.enroll(open);
        vm.expectRevert(InvertedGhost.AlreadyEnrolled.selector);
        ig.enroll(entryA);
    }

    /// The bud is frozen while a ghost trial is pending (seed-hardening).
    function test_pending_freeze() public {
        _post(FEE_CDT, 0, 0);
        uint32 entryA = _entry(alice, 0);
        uint256 pet = petNFT.mint(bob);
        vm.prank(bob);
        cc.budFromPet(entryA, 0, pet, 1);
        vm.prank(bob);
        uint32 attempt = cc.commitGhostTrial(entryA, 0);
        assertEq(attempt, 1);

        vm.startPrank(bob);
        vm.expectRevert(CommunityCampaign.BudPending.selector);
        cc.train(entryA, 0, 0, 1);
        vm.expectRevert(CommunityCampaign.BudPending.selector);
        cc.deleteBud(entryA, 0);
        vm.expectRevert(CommunityCampaign.BudPending.selector);
        cc.budFromPet(entryA, 0, pet, 2);
        vm.expectRevert(CommunityCampaign.BudPending.selector);
        cc.commitGhostTrial(entryA, 0);
        vm.expectRevert(CommunityCampaign.SeedNotReady.selector);
        cc.settleGhostTrial(bob, entryA, 0);
        vm.stopPrank();

        // aged-out seed block re-arms instead of racing on a zero hash
        vm.roll(400);
        (bool settled,,,) = cc.settleGhostTrial(bob, entryA, 0);
        assertFalse(settled);
        (bool pending,, uint64 tb,,) = cc.budDetail(bob, entryA, 0);
        assertTrue(pending);
        assertEq(tb, 404);

        // permissionless settle once the seed block exists; an untrained bud fails
        vm.roll(405);
        (bool s2,,, bool cert) = cc.settleGhostTrial(bob, entryA, 0);
        assertTrue(s2);
        assertFalse(cert);
        (pending,,,,) = cc.budDetail(bob, entryA, 0);
        assertFalse(pending);
        vm.prank(bob);
        cc.train(entryA, 0, 0, 1); // unfrozen
        vm.expectRevert(CommunityCampaign.NoPending.selector);
        cc.settleGhostTrial(bob, entryA, 0);
    }
}

/// BRAIN-kind ghosts: LIVE at deploy (owner ruling), flag kept as a kill-switch.
contract InvertedGhostBrainTest is IGBase {
    /// The kill-switch: an instance deployed with the flag off refuses BRAIN.
    function test_brain_kill_switch() public {
        InvertedGhost off = new InvertedGhost(
            engine,
            IIGRegistry(address(reg)),
            IIGPublisher(address(shop)),
            IIGTracks(address(tm)),
            IIGPetNFT(address(petNFT)),
            IIGBuds(address(cc)),
            IIGBuds(address(0)),
            IERC20(address(cdt)),
            IERC20(address(bytesTok)),
            false
        );
        vm.prank(carol);
        vm.expectRevert(abi.encodeWithSelector(InvertedGhost.GhostKindDisabled.selector, BRAIN));
        off.postChallenge(open, _spec(BRAIN), _terms(FEE_CDT, 0, 0));
        assertTrue(ig.brainGhostEnabled(), "production default is ON");
    }

    function test_brain_ghost_head_to_head() public {
        uint256 carolPet = petNFT.mint(carol); // untrained brain: a beatable boss
        InvertedGhost.GhostSpec memory s = _spec(BRAIN);
        s.sourceKind = 0; // SRC_PET
        s.petId = carolPet;
        vm.prank(carol);
        ig.postChallenge(open, s, _terms(FEE_CDT, 0, 0));
        uint256 ghost = ig.ghostCarIdOf(open);
        (bool posted, uint8 kind, uint256 gid) = ig.ghostOf(open);
        assertTrue(posted);
        assertEq(kind, BRAIN);
        assertEq(gid, ghost);
        (uint8 sk,,, uint256 srcCar,) = ig.ghostProvenance(open);
        assertEq(sk, 0);
        assertEq(srcCar, carolPet);

        uint32 entryA = _entry(alice, 0);
        ig.enroll(entryA);
        uint256 pet = _pet(bob, _publish(bob, 22), 64);
        bytes32 ghostBefore = _brainHash(ghost);
        vm.prank(bob);
        cc.budFromPet(entryA, 0, pet, 4242);
        _train(bob, entryA, 0, 96);
        (uint32 wins, bool cert) = _ghostTrial(bob, entryA, 0);
        emit log_named_uint("head-to-head wins/8", wins);
        assertTrue(cert, "raised bud fells the untrained brain ghost");
        assertGe(wins, cc.GHOST_WINS_NEEDED());
        assertEq(_brainHash(ghost), ghostBefore, "ghost clone frozen through the trial");
        (uint32 we,) = _winner();
        assertEq(we, entryA);
    }

    function test_brain_source_guards_and_exact_clone() public {
        uint256 bobPet = petNFT.mint(bob);
        InvertedGhost.GhostSpec memory s = _spec(BRAIN);
        s.petId = bobPet;
        vm.prank(carol);
        vm.expectRevert(InvertedGhost.NotYourBrain.selector);
        ig.postChallenge(open, s, _terms(FEE_CDT, 0, 0));
        s.sourceKind = 2; // WorldCampaign bud: not wired here
        vm.prank(carol);
        vm.expectRevert(InvertedGhost.BadSource.selector);
        ig.postChallenge(open, s, _terms(FEE_CDT, 0, 0));

        // a community bud the poster owns (provenance kind 1), exact frozen clone
        uint256 r = _publish(carol, 21);
        uint256 t2 = _publish(carol, 22);
        vm.prank(carol);
        uint32 normal = reg.registerWorld(_one(r), t2, 400, 100, 60, "normal");
        uint256 carolPet = _pet(carol, r, 16);
        vm.prank(carol);
        cc.budFromPet(normal, 0, carolPet, 1);
        s.sourceKind = 1;
        s.srcWorldId = normal;
        s.srcSlot = 0;
        vm.prank(carol);
        ig.postChallenge(open, s, _terms(FEE_CDT, 0, 0));
        (uint8 sk, uint32 sw,, uint256 sc,) = ig.ghostProvenance(open);
        assertEq(sk, 1);
        assertEq(sw, normal);
        assertEq(sc, cc.budCarId(carol, normal, 0));
        assertEq(_brainHash(ig.ghostCarIdOf(open)), _brainHash(sc), "exact frozen clone");
    }
}
