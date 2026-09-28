// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {QRaceEngine} from "./QRaceEngine.sol";
import "./QRaceBase.sol";

/// @title QRaceCkpt — checkpoint codec of RESUMABLE races (QRaceEngine.beginRace)
/// @notice Saves / restores the MUTABLE state of an open resumable race between
///         transactions; everything else is rebuilt from the recorded inputs by
///         QRaceRunner with runRace's own setup. DELEGATECALLed by QRaceRunner
///         with the memory-image handoff (engine storage; the image comes back
///         unchanged from `save`, restored from `load`). Blobs are SSTORE2
///         (data as the code of a fresh STOP-prefixed contract, <= 24,544 B
///         each): ~200 gas/byte, no fresh-slot SSTOREs.
library QRaceCkpt {
    /// Car struct words that are memory POINTERS (rebuilt, never checkpointed):
    /// histHash 10, histAct 11, histTile 12, cacheHash 14, cacheQ 15, model 18,
    /// histExt 19, cacheExt 20, histCrate 23, histHit 29, histDef 33,
    /// histHarvest 36, histDeliver 42, script 44 (of 47 words). MUST be updated
    /// with any change to QRaceEngine.Car (test/ResumableRace.t.sol would fail).
    uint256 internal constant CAR_WORDS = 47;
    uint256 internal constant CAR_PTR_MASK = 0x1412209cdc00;

    /// image entry: checkpoint the race into r.ckpt, return the image as is
    function save(QRaceEngine.Resume storage r, uint256 simPtr, uint256 len) external {
        imgReceive(len);
        QRaceEngine.Sim memory s = imgSim(simPtr);
        _checkpoint(r, s);
        imgReturn(len);
    }

    /// image entry: apply r.ckpt onto the freshly rebuilt race, return it
    function load(QRaceEngine.Resume storage r, uint256 simPtr, uint256 len) external {
        imgReceive(len);
        QRaceEngine.Sim memory s = imgSim(simPtr);
        address[] memory ck = r.ckpt;
        _restore(s, _read(ck));
        imgReturn(len);
    }

    /// SSTORE2 write of arbitrary bytes (the race inputs)
    function blob(bytes memory data) external returns (address) {
        return _blob(data);
    }

    function readBlob(address a) external view returns (bytes memory) {
        address[] memory v = new address[](1);
        v[0] = a;
        return _read(v);
    }

    // ------------------------------------------------ checkpoint codec (words)
    // [tick | pbpLen<<32 | rpsLen<<64 | duelOvLen<<96 | scriptBad<<128]
    // per car: its 32 scalar fields after `id` in 32-bit lanes (4 words), then
    //   (tabular cars) one word per
    //   Q-row cache entry: hash | packedRow<<32 (NN cars' caches are pure
    //   memos of the forward pass: dropped, recomputed identically)
    // pbp, rps (filled prefix), crateIntact, plotState, plotTendTick (16 per
    // word), itemPresent, duelOv (7 words per entry in use)
    function _checkpoint(QRaceEngine.Resume storage r, QRaceEngine.Sim memory s) internal {
        uint256 n = s.cars.length;
        uint256 cap = 1 + n * 4 + (s.pbpLen + 31) / 32 + (s.rpsLen + 31) / 32 + s.duelOvLen * 7
            + (s.crateIntact.length + 31) / 32 + (s.plotState.length + 31) / 32 + (s.plotTendTick.length + 15) / 16
            + (s.itemPresent.length + 31) / 32;
        for (uint256 i; i < n; i++) if (s.cars[i].kind == 0) cap += s.cars[i].cacheLen;
        uint256[] memory w = new uint256[](cap);
        uint256 k;
        w[k++] = uint256(s.tick) | (s.pbpLen << 32) | (s.rpsLen << 64) | (s.duelOvLen << 96) | (uint256(s.scriptBad) << 128);
        for (uint256 i; i < n; i++) {
            QRaceEngine.Car memory car = s.cars[i];
            // the 32 scalar fields after `id` (all <= 32 bits wide: int32 x/y,
            // bools, uint8/uint16 counters) packed 8 per word, in field order
            uint256 lane;
            for (uint256 f = 1; f < CAR_WORDS; f++) {
                if ((CAR_PTR_MASK >> f) & 1 == 1) continue;
                uint256 v;
                assembly ("memory-safe") { v := mload(add(car, shl(5, f))) }
                if (lane % 8 == 0) k++;
                w[k - 1] |= uint256(uint32(v)) << ((lane % 8) * 32);
                lane++;
            }
            if (car.kind == 0) {
                for (uint256 c; c < car.cacheLen; c++) w[k++] = uint256(car.cacheHash[c]) | (car.cacheQ[c] << 32);
            }
        }
        k = _putBytes(w, k, s.pbp, s.pbpLen);
        k = _putBytes(w, k, s.rps, s.rpsLen);
        k = _putBytes(w, k, s.crateIntact, s.crateIntact.length);
        k = _putBytes(w, k, s.plotState, s.plotState.length);
        for (uint256 c; c < s.plotTendTick.length; c++) {
            if (c % 16 == 0) k++;
            w[k - 1] |= uint256(s.plotTendTick[c]) << ((c % 16) * 16);
        }
        k = _putBytes(w, k, s.itemPresent, s.itemPresent.length);
        for (uint256 c; c < s.duelOvLen * 7; c++) w[k++] = s.duelOv[c];
        bytes memory raw;
        assembly ("memory-safe") {
            raw := w
            mstore(raw, shl(5, k))
        }
        // SSTORE2: one blob per <= 24,544 bytes (EIP-170)
        delete r.ckpt;
        for (uint256 off; off < raw.length; off += 24544) {
            uint256 len = raw.length - off < 24544 ? raw.length - off : 24544;
            bytes memory part = new bytes(len);
            for (uint256 j; j < len; j += 32) {
                assembly ("memory-safe") { mstore(add(add(part, 0x20), j), mload(add(add(raw, 0x20), add(off, j)))) }
            }
            r.ckpt.push(_blob(part));
        }
    }

    function _restore(QRaceEngine.Sim memory s, bytes memory raw) internal pure {
        uint256 k;
        uint256 h = _word(raw, k++);
        s.tick = uint16(h);
        s.pbpLen = uint32(h >> 32);
        s.rpsLen = uint32(h >> 64);
        s.duelOvLen = uint32(h >> 96);
        s.scriptBad = uint16(h >> 128);
        for (uint256 i; i < s.cars.length; i++) {
            QRaceEngine.Car memory car = s.cars[i];
            uint256 lane;
            for (uint256 f = 1; f < CAR_WORDS; f++) {
                if ((CAR_PTR_MASK >> f) & 1 == 1) continue;
                if (lane % 8 == 0) k++;
                uint256 v = uint32(_word(raw, k - 1) >> ((lane % 8) * 32));
                // x (1) / y (2) are int32: memory holds them sign-extended
                if (f == 1 || f == 2) v = uint256(int256(int32(uint32(v))));
                assembly ("memory-safe") { mstore(add(car, shl(5, f)), v) }
                lane++;
            }
            if (car.kind == 0) {
                for (uint256 c; c < car.cacheLen; c++) {
                    uint256 e = _word(raw, k++);
                    car.cacheHash[c] = uint32(e);
                    car.cacheQ[c] = e >> 32;
                }
            } else {
                car.cacheLen = 0; // NN memo cache: recomputed on demand
            }
        }
        k = _getBytes(raw, k, s.pbp, s.pbpLen);
        k = _getBytes(raw, k, s.rps, s.rpsLen);
        k = _getBytes(raw, k, s.crateIntact, s.crateIntact.length);
        k = _getBytes(raw, k, s.plotState, s.plotState.length);
        for (uint256 c; c < s.plotTendTick.length; c++) {
            if (c % 16 == 0) k++;
            s.plotTendTick[c] = uint16(_word(raw, k - 1) >> ((c % 16) * 16));
        }
        k = _getBytes(raw, k, s.itemPresent, s.itemPresent.length);
        for (uint256 c; c < s.duelOvLen * 7; c++) s.duelOv[c] = _word(raw, k++);
    }

    function _word(bytes memory raw, uint256 k) internal pure returns (uint256 v) {
        assembly ("memory-safe") { v := mload(add(add(raw, 0x20), shl(5, k))) }
    }

    function _putBytes(uint256[] memory w, uint256 k, bytes memory b, uint256 len) internal pure returns (uint256) {
        for (uint256 j; j < len; j += 32) {
            uint256 v;
            assembly ("memory-safe") { v := mload(add(add(b, 0x20), j)) }
            if (len - j < 32) v &= ~(type(uint256).max >> ((len - j) * 8)); // only the filled bytes
            w[k++] = v;
        }
        return k;
    }

    function _getBytes(bytes memory raw, uint256 k, bytes memory b, uint256 len) internal pure returns (uint256) {
        for (uint256 j; j < len; j += 32) {
            uint256 v = _word(raw, k++);
            if (len - j < 32) {
                // keep the (untouched) bytes past `len` exactly as rebuilt
                uint256 keep = type(uint256).max >> ((len - j) * 8);
                uint256 cur;
                assembly ("memory-safe") { cur := mload(add(add(b, 0x20), j)) }
                v = (v & ~keep) | (cur & keep);
            }
            assembly ("memory-safe") { mstore(add(add(b, 0x20), j), v) }
        }
        return k;
    }

    // ------------------------------------------------------------- SSTORE2
    /// data -> code of a fresh contract (STOP-prefixed so it can never run)
    function _blob(bytes memory data) internal returns (address a) {
        bytes memory init = abi.encodePacked(hex"600B5981380380925939F3", hex"00", data);
        assembly ("memory-safe") { a := create(0, add(init, 0x20), mload(init)) }
        require(a != address(0), "blob");
    }

    /// concatenated data of SSTORE2 blobs
    function _read(address[] memory blobs) internal view returns (bytes memory out) {
        uint256 total;
        for (uint256 i; i < blobs.length; i++) total += blobs[i].code.length - 1;
        out = new bytes(total);
        uint256 off;
        for (uint256 i; i < blobs.length; i++) {
            address a = blobs[i];
            uint256 len = a.code.length - 1;
            assembly ("memory-safe") { extcodecopy(a, add(add(out, 0x20), off), 1, len) }
            off += len;
        }
    }
}
