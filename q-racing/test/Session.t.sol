// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {TrackManager} from "../src/TrackManager.sol";
import {QRaceEngine} from "../src/QRaceEngine.sol";
import {PocketGP} from "../src/PocketGP.sol";
import {Bytes} from "../src/Bytes.sol";
import {PetNFT} from "../src/PetNFT.sol";
import {MockCDT} from "../src/MockCDT.sol";
import {Standings} from "../src/Standings.sol";
import {DailyMaze} from "../src/DailyMaze.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {TrackData} from "../script/TrackData.sol";

/// Session-key delegation: a browser burner key plays a pet on behalf of its
/// owner with zero per-action prompts. The invariants under test are the
/// value-safety ones: the burner ACTUATES, but every fee, reward, and per-wallet
/// limit belongs to the OWNER — the burner never holds BYTES, and it can never
/// touch the NFT (transfers/approvals stay strictly owner-controlled in PetNFT).
contract SessionTest is Test {
    TrackManager tm; QRaceEngine engine; PocketGP game; Bytes token; MockCDT cdt;
    PetNFT petNFT;

    address owner_ = address(0x0140);       // the pet owner (cold wallet)
    address burner = address(0xB012E5);     // the browser session key
    address other  = address(0x07E5);       // an unrelated key

    function setUp() public {
        tm = new TrackManager();
        engine = new QRaceEngine(tm);
        cdt = new MockCDT();
        game = new PocketGP(engine, tm, IERC20(address(cdt)));
        engine.setGame(address(game));
        tm.setGame(address(game));
        token = new Bytes(address(game));
        game.setToken(token);
        petNFT = new PetNFT(address(game));
        game.setPetNFT(petNFT);
        Standings st = new Standings();
        st.setWriter(address(game), true);
        game.setStandings(st);
        DailyMaze dm = new DailyMaze(tm);
        tm.setAuthor(address(dm), true);
        game.setDaily(dm);
        game.setTokenMinter(address(this), true);   // this test mints BYTES to fund wallets

        (uint8 w, uint8 h, bytes memory tiles) = TrackData.ROOKIE();
        uint256 trackId = tm.addTrack(w, h, tiles);
        PocketGP.Tier memory t;
        t.trackId = trackId; t.par = 0; t.entry = 0;
        t.purse = [uint32(25), 12, 5, 2];
        t.rivalEpsPct = 24;
        t.rivalIds = [uint256(0xA000), 0xA001, 0xA002];
        game.setTier(0, t);

        vm.warp(1_800_000_000);
        vm.roll(1000);
    }

    // ---- helpers ---------------------------------------------------------
    function _mkPet(address o) internal returns (uint256 id) {
        cdt.mint(o, 1000 ether);
        vm.startPrank(o);
        cdt.approve(address(game), type(uint256).max);
        id = game.createPet("p");
        vm.stopPrank();
    }

    function _grant(address o, address key, uint64 ttl) internal {
        vm.prank(o);
        game.grantSession(key, uint64(block.timestamp) + ttl);
    }

    /// Drive the pet to a first tier-0 WIN entirely through the session key,
    /// proving session covers train + race and that the purse lands on the OWNER.
    function _winViaSession(address key, uint256 id) internal {
        vm.startPrank(key);
        bool won;
        for (uint256 att; att < 14 && !won; att++) {
            for (uint256 b; b < 5; b++) game.trainBatch(id, 0, 20);   // ~100 training races
            for (uint256 i; i < 16; i++) {
                game.race(id, 0, uint32(0xACE + att * 131 + i));
                if (game.getPetByToken(id).wins > 0) { won = true; break; }
            }
            if (!won) game.clearHead(id);   // wipe a dud brain, retry (session-driven)
        }
        vm.stopPrank();
        require(won, "setup: never won via session");
    }

    // ---- TESTS -----------------------------------------------------------

    /// Grant + play via the session key: train advances the pet, and a race win
    /// pays the purse to the OWNER while the burner never holds a single BYTE.
    function test_grant_and_play_rewards_land_on_owner() public {
        uint256 id = _mkPet(owner_);
        _grant(owner_, burner, 7 days);

        // burner trains — the pet's brain (owner's asset) advances
        vm.prank(burner);
        game.train(id, 0);
        assertEq(game.getPetByToken(id).trainRaces, 1, "session train advanced the pet");

        // burner races to a win — purse mints to the OWNER, never the burner
        assertEq(token.balanceOf(owner_), 0, "owner starts with no BYTES");
        _winViaSession(burner, id);
        assertGe(token.balanceOf(owner_), 25, "purse landed on the owner");
        assertEq(token.balanceOf(burner), 0, "burner never received BYTES");
    }

    /// runDaily via the session key: any daily payout accrues to the OWNER's
    /// once-a-day slot, and the burner's slot/balance stay empty.
    function test_session_runDaily_credits_owner_slot() public {
        uint256 id = _mkPet(owner_);
        _grant(owner_, burner, 7 days);

        uint32 d = game.today();
        vm.prank(burner);
        game.runDaily(id);

        assertEq(token.balanceOf(burner), 0, "burner earns nothing from the daily");
        assertFalse(game.dailyClaimed(d, burner), "burner slot never consumed");
        // the claim, if the pet finished, is the OWNER's
        if (token.totalSupply() > 0) {
            assertTrue(game.dailyClaimed(d, owner_), "owner slot took any daily reward");
            assertEq(token.balanceOf(owner_), token.totalSupply(), "all minted BYTES are the owner's");
        }
    }

    /// Fees come from the OWNER's BYTES, never the burner's (feed burns owner).
    function test_session_fee_paid_from_owner_balance() public {
        uint256 id = _mkPet(owner_);
        _grant(owner_, burner, 7 days);
        token.mint(owner_, 100);        // owner funds their own care loop

        vm.prank(burner);
        game.feed(id);                  // SNACK_PRICE[0] == 10

        assertEq(token.balanceOf(owner_), 90, "feed burned the owner's BYTES");
        assertEq(token.balanceOf(burner), 0, "burner paid nothing and holds nothing");
    }

    /// After the session expires the burner can no longer act.
    function test_expired_session_reverts() public {
        uint256 id = _mkPet(owner_);
        _grant(owner_, burner, 1 hours);

        vm.warp(block.timestamp + 1 hours + 1);
        vm.prank(burner);
        vm.expectRevert(PocketGP.NotOwner.selector);
        game.train(id, 0);
    }

    /// Revoking kills the session immediately.
    function test_revoked_session_reverts() public {
        uint256 id = _mkPet(owner_);
        _grant(owner_, burner, 7 days);

        vm.prank(owner_);
        game.revokeSession();

        vm.prank(burner);
        vm.expectRevert(PocketGP.NotOwner.selector);
        game.train(id, 0);
    }

    /// A key that was never granted (wrong key) is rejected.
    function test_wrong_key_reverts() public {
        uint256 id = _mkPet(owner_);
        _grant(owner_, burner, 7 days);

        vm.prank(other);
        vm.expectRevert(PocketGP.NotOwner.selector);
        game.train(id, 0);
    }

    /// Transferring the pet away instantly strips the OLD owner's session from
    /// it — the session is resolved against ownerOf(id) at call time.
    function test_transfer_strips_old_owner_session() public {
        uint256 id = _mkPet(owner_);
        _grant(owner_, burner, 7 days);

        // works before transfer
        vm.prank(burner);
        game.train(id, 0);

        // owner transfers the NFT to a new owner (PetNFT: owner-only)
        vm.prank(owner_);
        petNFT.transferFrom(owner_, other, id);
        assertEq(petNFT.ownerOf(id), other, "pet moved");

        // the old owner's burner can no longer act on the moved pet
        vm.prank(burner);
        vm.expectRevert(PocketGP.NotOwner.selector);
        game.train(id, 0);
    }

    /// The session key cannot mint a pet "as" the owner: createPet always mints
    /// to msg.sender, so a burner call creates a pet the BURNER owns, not one for
    /// the owner. (createPet is deliberately out of session scope.)
    function test_session_key_cannot_createPet_for_owner() public {
        _mkPet(owner_);
        _grant(owner_, burner, 7 days);

        cdt.mint(burner, 1000 ether);
        vm.startPrank(burner);
        cdt.approve(address(game), type(uint256).max);
        uint256 newId = game.createPet("burnerpet");
        vm.stopPrank();

        assertEq(petNFT.ownerOf(newId), burner, "createPet mints to the caller, not the delegator");
    }

    /// The session key cannot move the NFT — PetNFT is untouched by sessions.
    function test_session_key_cannot_transfer_nft() public {
        uint256 id = _mkPet(owner_);
        _grant(owner_, burner, 7 days);

        vm.prank(burner);
        vm.expectRevert(PetNFT.NotAuthorized.selector);
        petNFT.transferFrom(owner_, burner, id);

        vm.prank(burner);
        vm.expectRevert(PetNFT.NotAuthorized.selector);
        petNFT.approve(burner, id);
    }

    /// Re-granting overwrites: the old key dies, the new key lives.
    function test_regrant_overwrites() public {
        uint256 id = _mkPet(owner_);
        _grant(owner_, burner, 7 days);
        _grant(owner_, other, 7 days);   // overwrite

        (address key,) = game.sessionOf(owner_);
        assertEq(key, other, "sessionOf reflects the latest grant");

        vm.prank(burner);               // old key is dead
        vm.expectRevert(PocketGP.NotOwner.selector);
        game.train(id, 0);

        vm.prank(other);                // new key works
        game.train(id, 0);
        assertEq(game.getPetByToken(id).trainRaces, 1, "new key drives the pet");
    }

    /// grantSession rejects a zero key and a non-future expiry, and clamps the
    /// duration to 30 days.
    function test_grant_validation_and_cap() public {
        vm.startPrank(owner_);
        vm.expectRevert(PocketGP.BadSession.selector);
        game.grantSession(address(0), uint64(block.timestamp + 1 days));

        vm.expectRevert(PocketGP.BadSession.selector);
        game.grantSession(burner, uint64(block.timestamp));   // not in the future

        // far-future expiry is clamped to now + 30 days
        game.grantSession(burner, uint64(block.timestamp + 100 days));
        vm.stopPrank();

        (, uint64 expiry) = game.sessionOf(owner_);
        assertEq(expiry, uint64(block.timestamp) + game.MAX_SESSION(), "capped at 30 days");
    }

    /// Fuzz the expiry boundary: any future expiry is stored clamped to 30 days,
    /// the session is live at grant time, and dead one second past the stored
    /// expiry. A non-future expiry always reverts.
    function testFuzz_expiry_boundaries(uint64 rawExpiry) public {
        uint256 id = _mkPet(owner_);
        uint64 nowTs = uint64(block.timestamp);
        uint64 cap = nowTs + game.MAX_SESSION();

        if (rawExpiry <= nowTs) {
            vm.prank(owner_);
            vm.expectRevert(PocketGP.BadSession.selector);
            game.grantSession(burner, rawExpiry);
            return;
        }

        vm.prank(owner_);
        game.grantSession(burner, rawExpiry);

        uint64 stored = rawExpiry > cap ? cap : rawExpiry;
        (address key, uint64 expiry) = game.sessionOf(owner_);
        assertEq(key, burner, "key stored");
        assertEq(expiry, stored, "expiry stored clamped");

        // live now (block.timestamp <= stored, since stored > nowTs)
        vm.prank(burner);
        game.train(id, 0);

        // dead one second after the stored expiry
        vm.warp(uint256(stored) + 1);
        vm.prank(burner);
        vm.expectRevert(PocketGP.NotOwner.selector);
        game.train(id, 0);
    }
}
