// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {TrackManager} from "../src/TrackManager.sol";
import {QRaceEngine} from "../src/QRaceEngine.sol";
import {PocketGP} from "../src/PocketGP.sol";
import {Bytes} from "../src/Bytes.sol";
import {PetNFT} from "../src/PetNFT.sol";
import {PetLens, IPetLens} from "../src/PetLens.sol";
import {MockCDT} from "../src/MockCDT.sol";
import {Standings} from "../src/Standings.sol";
import {Wagers, IGame} from "../src/Wagers.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {TrackData} from "../script/TrackData.sol";

/// @title Stage-1 breeding/stables migration — pets are ERC-721s and all pet
///        state rekeys address -> tokenId. These tests pin the invariants the
///        rest of the game leans on:
///        - createPet mints exactly one token, playable directly by id;
///        - every gameplay entrypoint is ownership-gated per-token (the old
///          activePet/setActivePet register was deleted entirely — gameplay
///          is token-keyed, so there is nothing left to "select");
///        - the CDT hatch fee is unchanged, and the hatch mints ZERO BYTES;
///        - the token-native view surface (getPetByToken / PetLens) resolves
///          a pet directly by id;
///        - transferring the NFT transfers effective control: the brain, the
///          finish record and the trophies ride with the token, and the old
///          owner loses all access to that token (NotOwner) until they mint
///          again.
contract PetNFTTest is Test {
    TrackManager tm; QRaceEngine engine; PocketGP game; Bytes token; MockCDT cdt; Wagers wag; PetNFT petNFT;
    PetLens lens;

    address alice = address(0xA11CE);
    address bob   = address(0xB0B);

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
        lens = new PetLens(game, petNFT);
        Standings st = new Standings();
        st.setWriter(address(game), true);
        game.setStandings(st);

        (uint8 w, uint8 h, bytes memory tiles) = TrackData.ROOKIE();
        uint256 tid = tm.addTrack(w, h, tiles);
        PocketGP.Tier memory t;
        t.trackId = tid; t.par = 0; t.entry = 0; t.purse = [uint32(25), 12, 5, 2];
        t.rivalEpsPct = 24; t.rivalIds = [uint256(0xA000), 0xA001, 0xA002];
        game.setTier(0, t);

        wag = new Wagers(engine, token, IGame(address(game)), IPetLens(address(lens)));
        engine.setCaller(address(wag), true);
        game.setTokenMinter(address(wag), true);

        vm.warp(1_800_000_000);
        vm.roll(1000);
    }

    // ---- helpers ---------------------------------------------------------
    function _fund(address who) internal {
        cdt.mint(who, 1000 ether);
        vm.prank(who);
        cdt.approve(address(game), type(uint256).max);
    }

    /// Create a pet for `who` and train it to HEALTHY. Returns its tokenId.
    function _healthy(address who) internal returns (uint256 id) {
        _fund(who);
        vm.startPrank(who);
        id = game.createPet("p");
        for (uint256 att; att < 10; att++) {
            for (uint256 b; b < 5; b++) game.trainBatch(id, 0, 20);      // ~100 training races
            for (uint256 i; i < 14 && game.healthOfToken(id) != 3; i++) game.race(id, 0, uint32(0xACE + att * 131 + i));
            if (game.healthOfToken(id) == 3) break;
            game.clearHead(id);
        }
        vm.stopPrank();
        require(game.healthOfToken(id) == 3, "setup: pet never reached HEALTHY");
    }

    // ---- mint --------------------------------------------------------

    function test_createPet_mints_one_token() public {
        _fund(alice);
        vm.prank(alice);
        uint256 id = game.createPet("Bit");

        assertEq(id, 1, "tokenIds start at 1");
        assertEq(petNFT.ownerOf(1), alice, "alice owns the token");
        assertEq(petNFT.balanceOf(alice), 1, "one token");
        assertEq(petNFT.totalMinted(), 1, "exactly one minted");
        PocketGP.Pet memory p = game.getPetByToken(id);
        assertTrue(p.exists, "pet resolves directly by token, no active-pet register");
    }

    function test_one_token_per_createPet_stable() public {
        _fund(alice);
        vm.startPrank(alice);
        uint256 a = game.createPet("one");
        uint256 b = game.createPet("two");
        vm.stopPrank();

        assertEq(a, 1);
        assertEq(b, 2, "second createPet mints the next id");
        assertEq(petNFT.balanceOf(alice), 2, "a wallet owns a stable");
        // No "active pet" concept left — both pets are directly playable by
        // id with zero switching tx, which the next test exercises.
        assertTrue(game.getPetByToken(a).exists, "first pet still resolves");
        assertTrue(game.getPetByToken(b).exists, "second pet resolves too");
    }

    /// The old setActivePet ownership gate is GONE along with the whole
    /// active-pet register (owner ruling: switching became a tx each time and
    /// dormant pets couldn't be raced). The equivalent token-keyed property:
    /// every gameplay entrypoint checks ownership of the EXPLICIT tokenId
    /// passed in, per-call — a non-owner can never act on a token, and the
    /// real owner can act on any number of her own tokens with no switching
    /// step between them.
    function test_pet_ownership_gates_gameplay() public {
        _fund(alice);
        _fund(bob);
        vm.prank(alice);
        uint256 aliceTok = game.createPet("a");   // id 1
        vm.prank(bob);
        game.createPet("b");                        // id 2

        // bob cannot act on a token he does not own
        vm.prank(bob);
        vm.expectRevert(PocketGP.NotOwner.selector);
        game.train(aliceTok, 0);

        // alice mints a second token and plays BOTH directly by id, no
        // switching tx required between them
        vm.prank(alice);
        uint256 aliceTok2 = game.createPet("a2");  // id 3
        vm.startPrank(alice);
        game.train(aliceTok2, 0);
        game.train(aliceTok, 0);
        vm.stopPrank();
        assertEq(game.getPetByToken(aliceTok).trainRaces, 1, "first pet still playable after minting a second");
        assertEq(game.getPetByToken(aliceTok2).trainRaces, 1, "second pet playable too");
    }

    // ---- CDT fee ---------------------------------------------------------

    function test_createPet_charges_cdt_fee() public {
        address rev = game.revDistributor();
        uint256 price = game.petPrice();
        assertGt(price, 0, "fee is set");

        cdt.mint(alice, 1000 ether);
        vm.startPrank(alice);
        cdt.approve(address(game), type(uint256).max);
        uint256 payerBefore = cdt.balanceOf(alice);
        uint256 revBefore = cdt.balanceOf(rev);
        game.createPet("paid");
        vm.stopPrank();

        assertEq(cdt.balanceOf(alice), payerBefore - price, "payer charged the fee");
        assertEq(cdt.balanceOf(rev), revBefore + price, "fee routed to revDistributor");
        assertEq(token.balanceOf(alice), 0, "hatch grants zero BYTES (arb-vector ruling - START_BYTES is gone)");
    }

    // ---- token-native views resolve directly by id ------------------------

    function test_views_resolve_through_token() public {
        uint256 id = _healthy(alice);

        // token-native surface reflects the pet directly, no address lookup
        assertEq(game.healthOfToken(id), 3, "healthOfToken resolves the pet");
        assertTrue(lens.scoutableToken(id), "PetLens.scoutableToken resolves the pet");
        assertGt(game.recentCount(id), 0, "finish record resolves by token");

        PocketGP.Pet memory pt = game.getPetByToken(id);
        assertTrue(pt.exists);
        assertGt(pt.trainRaces, 0, "trained pet has training races");
    }

    // ---- the point of the whole stage: control follows the token ---------

    function test_transfer_moves_brain_record_and_control() public {
        uint256 id = _healthy(alice);

        // Snapshot the trained brain: it is keyed by tokenId in the engine.
        (uint32 statesBefore,,) = engine.brainStats(id);
        assertGt(statesBefore, 0, "brain has learned states");
        uint32 recBefore = game.recentCount(id);
        assertGt(recBefore, 0, "alice built a finish record");
        (uint16[8] memory troBefore,) = game.getProgress(id);

        // Alice sells the NFT to Bob.
        vm.prank(alice);
        petNFT.transferFrom(alice, bob, id);
        assertEq(petNFT.ownerOf(id), bob, "bob owns the token now");

        // Old owner immediately loses ALL access to this specific token: every
        // gameplay entrypoint on it now reverts for her (the token-native
        // record itself — brain, finish record, trophies — is untouched by
        // the transfer, since it never depended on who calls).
        vm.prank(alice);
        vm.expectRevert(PocketGP.NotOwner.selector);
        game.race(id, 0, 1);

        // New owner controls the SAME brain, finish record and trophies with
        // zero switching step — just calls by tokenId directly.
        assertEq(game.healthOfToken(id), 3, "bob inherits a HEALTHY pet");
        assertEq(game.recentCount(id), recBefore, "finish record rode with the token");
        (uint16[8] memory troBob,) = game.getProgress(id);
        for (uint256 i; i < 8; i++) assertEq(troBob[i], troBefore[i], "trophies rode with the token");

        (uint32 statesAfter,,) = engine.brainStats(id);
        assertEq(statesAfter, statesBefore, "same brain, unchanged by transfer");

        // Bob races with the inherited brain — a real, non-training race runs.
        vm.prank(bob);
        game.race(id, 0, 42);
        assertGe(game.recentCount(id), recBefore, "bob's race extends the inherited record");
    }

    function test_transferred_owner_can_mint_fresh() public {
        uint256 id = _healthy(alice);
        vm.prank(alice);
        petNFT.transferFrom(alice, bob, id);

        // Alice has no pet left to act on — but can hatch a brand new one.
        _fund(alice);
        vm.prank(alice);
        uint256 fresh = game.createPet("again");
        assertEq(fresh, 2, "next sequential id");
        assertEq(petNFT.ownerOf(fresh), alice, "alice owns the fresh token");
        assertEq(game.healthOfToken(fresh), 0, "fresh pet starts UNRATED");
    }
}
