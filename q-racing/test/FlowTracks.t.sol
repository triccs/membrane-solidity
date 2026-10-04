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

    /// The 2026-10-02 kinds (W2 speed, W3/W4 v2 verb families) pinned to the
    /// research twin that measured them (research/campaign-trials.md §16-§17).
    function test_twin_hashes_2026_10_02() public pure {
        _pin(11, 0, 9, 12, 0x0ec34dbbf2a453bce715e70445d720373e48a0a42c25f363da7c44d7f5fca10a);
        _pin(11, 7, 11, 32, 0x8fbd4fbf7b3b1d36876db461d30c67cb236aa6e249af2ef517fcb43cfc9fbf75);
        _pin(11, 1003, 13, 28, 0x48eb04a4b820569b7132d9472af6fa0527425b6d538408d2eb26ddf86079b80e);
        _pin(12, 0, 14, 22, 0xf10f53b4142a11ef441c5950f308bb52cd3b6faaf1f2171d2e1eeb358071c357);
        _pin(12, 7, 10, 22, 0xec1852d284457bcb710f396fd7d0844c0a72c24f80249abb4225eb50f4200de3);
        _pin(12, 1003, 13, 18, 0xec93064bc772efbb2bbe20429b3436452f6b6b7afcd3116d44f6e8adfbeebbcc);
        _pin(13, 0, 13, 40, 0x9a7c84f5236ce60361fd2d62ecc55bb78e92ccec1c6b3698346ce2ece6572739);
        _pin(13, 7, 15, 44, 0x95630609d05c1f9da5d1b5e8c9f5b3f88b2684597b5fb8e79b7a2b72c9556c22);
        _pin(13, 1003, 13, 52, 0x6b90caed31c3d5b74e55cc07e47e620c723a716bd5fd3556330ce64b1fc251cb);
        _pin(14, 0, 6, 8, 0xdbcedf43318c68a12af8ee862f283a758e553e7f3eaf931608e6f1cb98071641);
        _pin(14, 7, 6, 9, 0xbf2e3f95978fb97d05e55b6fcdc5193f7782a247ada802b97e7c526529627be2);
        _pin(14, 1003, 6, 9, 0xbf2e3f95978fb97d05e55b6fcdc5193f7782a247ada802b97e7c526529627be2);
        _pin(15, 0, 7, 16, 0x374d14c3230cb2281525eda56679e3271cd3ce035fdd286201ca2bda3a4faf3a);
        _pin(15, 7, 6, 12, 0x60bc98dbab93913e8dd1ced1afbc73b34e55e9b346130ab7d14a5e3fc24e24ca);
        _pin(15, 1003, 6, 8, 0x949c21e6ba893d2c15790a9da45c20e156d77e73e8ec3ba5816a5dc3d106f5d9);
        _pin(16, 0, 12, 9, 0x9fd3d054d63d0070dbed790e9914624a8ab0306c8488e5cef7263a08154a7302);
        _pin(16, 7, 10, 9, 0x44e3b1519e5892628548e4a8770b53b68e6816ccd9bc2190cf5295acc4707188);
        _pin(16, 1003, 10, 9, 0x44e3b1519e5892628548e4a8770b53b68e6816ccd9bc2190cf5295acc4707188);
        _pin(17, 0, 12, 14, 0x93ec729695b28eac895be836a1b400a52366b439af5b3d5fc18738f6a3f6e0b1);
        _pin(17, 7, 15, 13, 0x157e8f17e33a3114cb59e418eec71fc09ef7ba3046795483bc4067af26bb7300);
        _pin(17, 1003, 11, 15, 0xac83b2edb0b2e85c58120f3c7857ce3f33640ff3e46b5dd8d602a5c036f95aaa);
        _pin(18, 0, 6, 7, 0x1233a2874b1519ab8554cb99b8ca9b5b82ec2939c8c01678166ca05420b0124c);
        _pin(18, 7, 6, 8, 0xe8c9af3afd4de1752bc6a4135d84ed9950a0639874a78c5b3adc068adeafa840);
        _pin(18, 1003, 6, 8, 0x17586530ee1239141c9391f1454f4b01fbcbc48299ee391fbde4f4288f0d2e72);
        _pin(19, 0, 7, 19, 0x479222640b7f0364cd6f970fd1b50b8f2e3aa358a712a204aec20b746e27c36c);
        _pin(19, 7, 6, 9, 0x1b37fee6cff1c1ce9fc2515160af9d822b6917e380ff7ee2de6fd35c1f2d32c0);
        _pin(19, 1003, 6, 8, 0xe8c9af3afd4de1752bc6a4135d84ed9950a0639874a78c5b3adc068adeafa840);
        _pin(20, 0, 12, 9, 0x51950d8d12cba425007d9aa175f1351f1b1acde9e064404c8857b6d1685b6168);
        _pin(20, 7, 10, 9, 0x1bd298ff3356c82418d1d2b4c52523ef62f49a25a4fe76467719d1445dfcb6d1);
        _pin(20, 1003, 12, 9, 0x3e1bb77c2eff3079803d539763f7cae2c7b17ac6e6de38b6426ebf525436bcfb);
        _pin(21, 0, 10, 12, 0xc67dcd2ebbb3cf2693a805043f1e5db999de82dbc7e8ad1335e416834a8e0362);
        _pin(21, 7, 12, 15, 0x9712bea4b8f11d4d11db64ae16d899fe31ef5dd7283c4237f4eb7bdff4855860);
        _pin(21, 1003, 11, 17, 0x1c4e0bd638a17e407ff853a8b0e3dc3a7060884e8e7e161ea06b730dc969f572);
    }

    /// The 2026-10-03 kinds (W5 carry / W6 field on the flow convention) pinned to
    /// the research twin that measured them (research/campaign-trials.md s23;
    /// scratch w56/fgen.js == demo/engine.js ENGINE.worldMaze.flowTiles).
    function test_twin_hashes_2026_10_03() public pure {
        _pin(22, 0, 11, 20, 0xf46021e6f275337e9d4df7db989465a0aab31285cb0ff0b9152c5909353ee4d2);
        _pin(22, 7, 13, 20, 0x3d1a3ee8fc99a3a4fe63134ee2d29b353a2cde8a9aebbae1716726e9069b9071);
        _pin(22, 1003, 10, 18, 0x3a6ededc66884eb553133bf09c9435dacc216cb44c6ce509dbb0041fad9a1cae);
        _pin(23, 0, 9, 20, 0x2d960d21fe51a76a64b380432d3e6b127124a065deddecb6428a2a7941039985);
        _pin(23, 7, 11, 18, 0x88b206e25042fdd6a3686fc7ed2e3d9b1eebcc6653b4f9840341fe78f8e669fe);
        _pin(23, 1003, 13, 18, 0x6fc1aca1d2a69fa21183735f4c9b7349c6466dfaf4c4537c6e977c8f48bc2bc2);
        _pin(24, 0, 14, 32, 0xb47965ca6af3c48e88f4a8743d8b0e4eab754da17cd508552779156abd4b15f2);
        _pin(24, 7, 15, 24, 0xd9fdee461530f6d8ff7b84b215e437e49671df1122f87df9e891b9a7329dbd5e);
        _pin(24, 1003, 18, 28, 0xa132f233314473399c1042e7fcf6a3f632b78a6a090bb3883066489f86235935);
        _pin(25, 0, 10, 19, 0x84794698f99766149a05829cc8d22d1bcc8ec67fc6fa3f1e4cbac178a4ebfcf4);
        _pin(25, 7, 11, 17, 0xa2bb7b228fe2411c6a196f15c3c37fe03ea24440cd7665f4d6e27b577729db06);
        _pin(25, 1003, 14, 19, 0xc2d46b5ce1167211f0c36cdb521d913de948a9a5963289dc5f3269cab93f07a9);
        _pin(26, 0, 13, 20, 0xfcd42b19b6a9124ce4f91c7db2de483069e5fb627663a748dfd5f972724aabf1);
        _pin(26, 7, 12, 20, 0xb945510d6bb01613ae3269ada68a2687bb7abc148cd519b6efe8d896675209c6);
        _pin(26, 1003, 15, 21, 0x56d243141887bc6fdf84a8ef3c1a6555db4a3482f356a567e0c104e37a09d3c8);
    }

    /// The 2026-10-04 DAILY kinds (W2 SDAILY, W5 DMIX2) pinned to the research twin
    /// that measured them (research/dailies-difficulty.md §7; scratch gd/speed.js
    /// "sdaily" / gd/fgen.js "dmix2" == demo/engine.js ENGINE.worldMaze.flowTiles).
    function test_twin_hashes_2026_10_04() public pure {
        _pin(27, 0, 13, 34, 0xda23fc1fc8063bb2117d11c1b72bbc5ed9108f9e3ad5a361ac328eb0d93fa8fd);
        _pin(27, 7, 10, 50, 0xdfeb2ac49d29c914e5175f326b3f2cc4cf96cdc8ef17e0f8264081efbad9274f);
        _pin(27, 1003, 12, 40, 0x2b2cc8b0bb8f1862a6cb779eec754b7205c1a68eced61aaf8b79268979aa92c1);
        _pin(28, 0, 11, 34, 0x54da8b7ffba86f55f7da6703ab072bc71738fb4d78af99a123c5b626909d3d19);
        _pin(28, 7, 13, 36, 0x29be42907878e952836af7a71a1cfa9840f0b92f057a9ea4be18b02fbeff3670);
        _pin(28, 1003, 12, 36, 0xe30b8d6a49248a0025125f3258d469d3b9bd6b123a2428c7f1f63e37255e7fa7);
    }

    /// SDAILY is the STRIAL program with every 13-stride boost-vs-road junction's
    /// boost lane on the WEST (side flag 1): checked on 200 programs.
    function test_sdaily_boost_west() public pure {
        for (uint256 s; s < 200; s++) {
            FlowTracks.Prog memory p = FlowTracks.program(FlowTracks.KIND_SDAILY, s);
            for (uint256 i; i < p.n; i++) {
                if (p.op[i] == FlowTracks.OP_J && p.c[i] == 6 && p.a[i] == 13) assertEq(p.b[i], 1, "13-stride boost/road lane west");
            }
        }
    }

    /// DMIX2: two item / deposit pairs, each pair on opposite lane types.
    function test_dmix2_pairs_opposite() public pure {
        for (uint256 s; s < 200; s++) {
            FlowTracks.Prog memory p = FlowTracks.program(FlowTracks.KIND_DMIX2, s);
            uint256 k;
            uint8[4] memory tex;
            for (uint256 i; i < p.n; i++) {
                if (p.op[i] == FlowTracks.OP_J) tex[k++] = p.c[i];
            }
            assertEq(k, 4, "four carry junctions");
            // texture 20 + 2 * isDeposit + onSlow
            assertEq(tex[0] / 2, 10, "item");
            assertEq(tex[1] / 2, 11, "deposit");
            assertEq(tex[2] / 2, 10, "item");
            assertEq(tex[3] / 2, 11, "deposit");
            assertTrue(tex[0] % 2 != tex[1] % 2 && tex[2] % 2 != tex[3] % 2, "each pair on opposite lane types");
        }
    }
}
