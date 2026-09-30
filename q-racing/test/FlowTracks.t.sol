// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {FlowTracks} from "../script/FlowTracks.sol";

/// Pins script/FlowTracks.sol to its Python twin (the research harness that
/// measured the W1 curriculum, research/campaign-trials.md §3): tile hashes of
/// fixed draws of every family. A mismatch means the on-chain content is no
/// longer the measured content.
contract FlowTracksTest is Test {
    function _pin(uint8 kind, uint256 seed, uint8 w, uint8 h, bytes32 hsh) internal pure {
        (uint8 ww, uint8 hh, bytes memory t) = FlowTracks.tiles(kind, seed);
        assertEq(ww, w, "w");
        assertEq(hh, h, "h");
        assertEq(keccak256(t), hsh, "tiles");
    }

    function test_twin_hashes() public pure {
        _pin(0, 0, 15, 15, 0x2dae510ca3d098dcd490b06fabbcc8a681ab725cefb10d47b6f5062132f6e5ed);
        _pin(0, 7, 21, 22, 0x2b38a5355643cbb9abd078938fd78f62e4a1b797383f76e2859332a2ff9e4320);
        _pin(0, 1003, 22, 20, 0x8bb90ac1f4dd82bdf92c012a0dc166ff160dabcf60f856df0663cef96a934288);
        _pin(1, 0, 7, 13, 0x4f41160bad6153a9e727f73e31f0c307792b9c291666e4334a7e14dbf4819734);
        _pin(1, 7, 7, 9, 0x98a932f5a2fb58952762b50a41aa9c0a1f9d9af5f1d730dcd21c199b76c524f1);
        _pin(2, 0, 7, 27, 0xa570f9dcd0ee44777b1ce1fc2507c738f7560bec3885e9aa7d72f82048a74957);
        _pin(2, 1003, 7, 21, 0x375dbcfc92526492d2074570a382ecf6d5e349dc34a1080620c8579ae4ab33d2);
        _pin(3, 0, 7, 19, 0x21c0c11cc30af39d383510dadbaadd1b49faff2eb758070ebfe2e4f669e928fb);
        _pin(3, 1003, 7, 25, 0xc386dcd98860a908570cd46835512d8eeca17db96ace772f524240e0867233d9);
        _pin(4, 0, 15, 38, 0xd2e2852585dc5b04f3caf9fc3b8528b878a15f7e43d192a9ba7ff59396af3309);
        _pin(4, 7, 13, 36, 0x317b747ed64070962040379733a134de1bdb6313848c7854717ea428926d9c7c);
        _pin(4, 1003, 12, 38, 0xa492faec20cea9be79107effad6c372c85cfdf7892ad771ff2373c8631ca9cce);
        // verb families (W3 hurdles / W4 crates)
        _pin(5, 0, 7, 13, 0x28cfbe3b0b9301e7a656722e94c0d3efe2f258724b891b8ee880374301df6442);
        _pin(5, 7, 7, 9, 0xec8c6ff41b25ba83ff7717b65c0754f1f43bd4a63103c7810043d40100571477);
        _pin(6, 0, 7, 19, 0xc22e38d6d8c15de5251ca1d0ac745ebc9aef32ee3e9207c9b3e1f738655475c8);
        _pin(6, 7, 7, 23, 0x5594d4ed704e46871f6527e6cfe94517b05afe032114cf29ee4810766ef6e4f7);
        _pin(7, 0, 7, 14, 0xdc4144731c48155d62cbf792f383396535d7ee4e6722bac23a6ee96517fa758d);
        _pin(7, 7, 7, 14, 0x73a321e825874fdb2f0d3d0ca127c06ad098f1e141385f1358ad18391a0d91f7);
        _pin(8, 0, 7, 9, 0x4f81b1f6aa50a6168223a4dc36038af848b966a5f413eca5eb432b3e53d4b1e8);
        _pin(8, 7, 7, 11, 0x5046101b61dc8785378a62d4c8b2ecc4b2c9692bd9282e42930e6b90ccb5f353);
        _pin(9, 0, 7, 19, 0xa8c2d39cb433764a35cd23f2689b9b0381c2ebfcdb6176c228ee0ccf0a695a70);
        _pin(9, 7, 7, 17, 0x5d47e2182e6f3fd9c8fe4cc59059c0dbda8fecc4fb8232f66c4507bcb4661e99);
        _pin(10, 0, 9, 14, 0x8566e28f3415c2fca602be4575054360249bf6d580e070d789c9d7ecec26e365);
        _pin(10, 7, 8, 14, 0xa1f66858a0683c9c9428663fe0844c619ab5db20cc886caba780b3827a45c414);
    }
}
