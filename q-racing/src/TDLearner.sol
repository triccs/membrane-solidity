// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {QRaceEngine} from "./QRaceEngine.sol";
import {QBrainLib} from "./QBrainLib.sol";
import {BrainLearner} from "./BrainLearner.sol";
import {ILearner} from "./BrainStore.sol";
import "./QRaceBase.sol";

/// @title TDLearner — v1's TD(0) learning rule as a PURE/VIEW learner (diff out)
/// @notice The permissionless-learner reference (research/rules-modules.md
///         §4b): BrainLearner.applyQUpdates re-expressed for the STATICCALL
///         path. Same reverse pass, same rewards (BrainLearner's internal
///         actionReward / eventReward / defCredit), same F1 fixed point and
///         clamps — but every storage READ goes through the store's views
///         (qWord) behind an in-memory overlay (so a later step of the reverse
///         pass sees an earlier step's write, exactly as the in-place SLOAD
///         does), and every WRITE becomes a diff record:
///           tabular: one DIFF_Q record per written state, in FIRST-WRITE
///                    order with its final row (so BrainStore.applyLearned
///                    pushes qStates in the in-place order);
///           NN:      every packed weight word (DIFF_NN), = QBrainLib.flush.
///         Registered for a clone of v1 it trains byte-identically to the
///         linked BrainLearner (test/BrainStorePlug.t.sol parity test) — which
///         is how the gas of moving v1 onto the permissionless path was
///         measured. v1 itself stays on the trusted in-place path (cheaper);
///         this contract is the template a third-party learner forks.
contract TDLearner is ILearner {
    uint256 internal constant DIRTY = 1 << 255;

    function learn(address store, uint256 simPtr, uint256 len) external view returns (uint256[] memory diff) {
        imgReceive(len);
        QRaceEngine.Sim memory s = imgSim(simPtr);
        return _learn(IBrainView(store), s);
    }

    function _learn(IBrainView bs, QRaceEngine.Sim memory s) internal view returns (uint256[] memory diff) {
        uint256 n = s.cars.length;
        uint256 cap;
        for (uint256 c; c < n; c++) {
            if (!s.writable[c]) continue;
            QRaceEngine.Car memory car = s.cars[c];
            if (car.kind != 0) {
                (, uint256 nw) = QBrainLib.paramsOf(car.kind);
                cap += nw;
            } else {
                cap += car.histLen;
            }
        }
        diff = new uint256[](cap * 3);
        uint256 d;
        uint8[] memory order = s.order;
        for (uint256 c; c < n; c++) {
            if (!s.writable[c]) continue; // the write gate, as BrainLearner
            QRaceEngine.Car memory car = s.cars[c];
            uint256 rank;
            for (uint256 r; r < n; r++) if (order[r] == uint8(c)) { rank = r; break; }
            if (car.kind != 0) d = _nn(s, car, rank, diff, d);
            else d = _tabular(bs, s, car, rank, diff, d);
        }
        assembly ("memory-safe") { mstore(diff, d) }
    }

    /// BrainLearner's NN branch verbatim, flush -> DIFF_NN records.
    function _nn(QRaceEngine.Sim memory s, QRaceEngine.Car memory car, uint256 rank, uint256[] memory diff, uint256 d)
        internal
        pure
        returns (uint256)
    {
        uint256 len = car.histLen;
        int256[] memory pc = BrainLearner.pickupCredit(s, car, len);
        int256[4] memory qs;
        int256[9] memory qs9;
        int256[10] memory qs10;
        int256[16] memory hs;
        uint256[] memory noNext;
        int256 ret; // realised return (kind 3: the lower-bound JUMP target)
        for (uint256 ii = len; ii > 0; ii--) {
            uint256 i = ii - 1;
            bool terminal = i + 1 >= len;
            int256 reward;
            if (car.kind >= 3) {
                uint16 toTile = terminal
                    ? uint16(uint256(int256(car.y)) * s.trk.w + uint256(int256(car.x)))
                    : car.histTile[i + 1];
                reward = BrainLearner.actionReward(s, car, rank, car.histTile[i], toTile, car.histAct[i] & 0x80 != 0, i, len);
            } else {
                uint16 lastTileIdx = i == 0
                    ? uint16(uint256(int256(car.y)) * s.trk.w + uint256(int256(car.x)))
                    : car.histTile[i - 1];
                reward = BrainLearner.actionReward(s, car, rank, lastTileIdx, car.histTile[i], BrainLearner.p1Wall(s, car), i, len);
            }
            reward += BrainLearner.eventReward(s, car, i, EV_SMASH);
            reward += BrainLearner.eventReward(s, car, i, EV_HIT);
            reward += BrainLearner.eventReward(s, car, i, EV_HARVEST);
            reward += BrainLearner.eventReward(s, car, i, EV_DELIVER);
            if (pc.length != 0) reward += pc[i];
            reward += BrainLearner.defCredit(car, s.mode, i);
            uint256[] memory active = QBrainLib.activeFrom(car.histHash[i], car.histExt[i]);
            uint256[] memory nextActive =
                terminal ? noNext : QBrainLib.activeFrom(car.histHash[i + 1], car.histExt[i + 1]);
            if (car.kind == 1) {
                QBrainLib.trainStepLinear(car.model, active, car.histAct[i], reward, terminal, nextActive, s.cfg.alphaPpm);
            } else if (car.kind == 2) {
                QBrainLib.trainStepMLP(car.model, active, car.histAct[i], reward, terminal, nextActive, s.cfg.alphaPpm, qs, hs, s.cfg.nnTrainMask);
            } else if (car.kind == 3) {
                ret = QBrainLib.returnStep(reward, terminal, ret);
                QBrainLib.trainStepMLP9(car.model, active, car.histAct[i] & 0x0F, reward, terminal, nextActive, s.cfg.alphaPpm, qs9, hs, s.cfg.nnTrainMask, ret);
            } else {
                QBrainLib.trainStepMLP10(car.model, active, car.histAct[i] & 0x0F, reward, terminal, nextActive, s.cfg.alphaPpm, qs10, hs, s.cfg.nnTrainMask);
            }
        }
        uint256[] memory w = QBrainLib.packWords(car.model, car.kind);
        for (uint256 i; i < w.length; i++) {
            diff[d] = car.id;
            diff[d + 1] = (uint256(2) << 248) | i; // DIFF_NN
            diff[d + 2] = w[i];
            d += 3;
        }
        return d;
    }

    /// Overlay read: the row as the in-place pass would SLOAD it now (this
    /// pass's own write if any, else the store's word). Open addressing, keys
    /// hash + 1, never resized (load <= 1/2), so a slot is stable.
    function _get(IBrainView bs, uint256 id, uint256[] memory hk, uint256[] memory hv, uint32 h)
        internal
        view
        returns (uint256 slot, uint256 w)
    {
        uint256 mask = hk.length - 1;
        uint256 key = uint256(h) + 1;
        slot = (uint256(h) * 0x9E3779B1) & mask;
        while (true) {
            uint256 k = hk[slot];
            if (k == key) return (slot, hv[slot]);
            if (k == 0) {
                w = bs.qWord(id, h);
                hk[slot] = key;
                hv[slot] = w;
                return (slot, w);
            }
            slot = (slot + 1) & mask;
        }
    }

    struct Tab {
        uint256[] hk;
        uint256[] hv;
        uint256[] dirty; // table slots in first-write order
        uint256 nd;
    }

    /// BrainLearner's tabular branch verbatim over the overlay.
    function _tabular(
        IBrainView bs,
        QRaceEngine.Sim memory s,
        QRaceEngine.Car memory car,
        uint256 rank,
        uint256[] memory diff,
        uint256 d
    ) internal view returns (uint256) {
        uint256 len = car.histLen;
        int256[] memory pc = BrainLearner.pickupCredit(s, car, len);
        Tab memory t;
        {
            uint256 size = 16;
            while (size < 2 * len) size <<= 1;
            t.hk = new uint256[](size);
            t.hv = new uint256[](size);
            t.dirty = new uint256[](len);
        }
        for (uint256 ii = len; ii > 0; ii--) {
            uint256 i = ii - 1;
            uint32 hash = car.histHash[i];
            uint8 action = car.histAct[i];
            int256 reward;
            {
                uint16 lastTileIdx = i == 0
                    ? uint16(uint256(int256(car.y)) * s.trk.w + uint256(int256(car.x)))
                    : car.histTile[i - 1];
                reward = BrainLearner.actionReward(s, car, rank, lastTileIdx, car.histTile[i], BrainLearner.p1Wall(s, car), i, len);
            }
            reward += BrainLearner.eventReward(s, car, i, EV_SMASH);
            reward += BrainLearner.eventReward(s, car, i, EV_HIT);
            reward += BrainLearner.eventReward(s, car, i, EV_HARVEST);
            reward += BrainLearner.eventReward(s, car, i, EV_DELIVER);
            if (pc.length != 0) reward += pc[i];

            (uint256 slot, uint256 wcur) = _get(bs, car.id, t.hk, t.hv, hash);
            int8[4] memory q = (wcur & Q_SEEN_BIT != 0) ? _unpackQ(wcur) : BrainLearner.emptyQ();
            int256 oldValue = q[action];
            int256 nextMax = 0;
            if (i + 1 < len) {
                uint32 nh = car.histHash[i + 1];
                int8[4] memory nq;
                (, uint256 wn) = _get(bs, car.id, t.hk, t.hv, nh);
                if (wn & Q_SEEN_BIT != 0) nq = _unpackQ(wn);
                else {
                    uint256 ci = cacheFind(car, nh);
                    if (ci != type(uint256).max) nq = _unpackQ(car.cacheQ[ci]);
                }
                nextMax = nq[0];
                for (uint256 k = 1; k < 4; k++) if (nq[k] > nextMax) nextMax = nq[k];
            }
            int256 new1e6 = oldValue * 1e6
                + (int256(uint256(s.cfg.alphaPpm)) * (reward * 1e6 + GAMMA_PPM * nextMax - oldValue * 1e6)) / 1e6;
            int256 rounded = (new1e6 + (new1e6 >= 0 ? int256(500_000) : int256(-500_000))) / 1e6;
            if (rounded > MAX_Q) rounded = MAX_Q;
            if (rounded < MIN_Q) rounded = MIN_Q;
            q[action] = int8(rounded);

            if (t.hv[slot] & DIRTY == 0) t.dirty[t.nd++] = slot; // first write of this state
            t.hv[slot] = _packQ(q) | DIRTY;
            uint256 ci2 = cacheFind(car, hash);
            if (ci2 != type(uint256).max) car.cacheQ[ci2] = _packQ(q);
            else { car.cacheHash[car.cacheLen] = hash; car.cacheQ[car.cacheLen] = _packQ(q); car.cacheLen++; }
        }
        for (uint256 j; j < t.nd; j++) {
            uint256 slot = t.dirty[j];
            diff[d] = car.id;
            diff[d + 1] = (uint256(1) << 248) | (t.hk[slot] - 1); // DIFF_Q
            diff[d + 2] = t.hv[slot] & 0xFFFFFFFF;
            d += 3;
        }
        return d;
    }
}
