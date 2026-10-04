// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {QRaceEngine} from "./QRaceEngine.sol";
import {QBrainLib} from "./QBrainLib.sol";
import {TileTable} from "./TileTable.sol";
import {BrainStore} from "./BrainStore.sol";
import "./QRaceBase.sol";

/// @title BrainLearner — the brains' learning rule (TD update), linked into BrainStore
/// @notice The reverse-pass TD(0) update of every training race (tabular F1
///         fixed-point rows with the storage-first old value / storage-then-
///         cache bootstrap, and the NN train steps + flush) and its reward
///         function (P1/D7 action reward + the L2 EVENT-REWARD table), moved
///         VERBATIM out of QRaceEngine.applyQUpdates. It runs DELEGATECALLed by
///         BrainStore.learn, i.e. in the permanent store's own storage, so every
///         read and write is the old in-place one (same values, same qStates
///         order, same gas shape). It is linked at BrainStore deploy, so a
///         brain's learning rule is as permanent as the brain; rules modules
///         never reach it (they are STATICCALLed and write nothing).
library BrainLearner {
    /// Image entry: calldata = selector | Brains slot | simPtr | len | image
    /// (forwarded by BrainStore.learn). Trains every writable car in place.
    function train(BrainStore.Brains storage b, uint256 simPtr, uint256 len) external {
        imgReceive(len);
        QRaceEngine.Sim memory s = imgSim(simPtr);
        applyQUpdates(b, s, s.order);
    }

    /// contract.rs:2095-2165. P1: uses the car's FINAL hitWall for every step.
    /// `hitWall` param: kind-0/1/2 call sites pass car.hitWall — the P1 parity
    /// quirk (the FINAL tick's flag stamped on every step), byte-exact legacy.
    /// Kind-3 passes the TRUE per-step flag (histAct bit 7): on jump-required
    /// tracks a DNF race almost always ends on a bounce (the frozen argmax at a
    /// hurdle state is a wall bump), so P1 stamped -8 onto every step —
    /// including the jump steps that are the ONLY ones training under mask
    /// 0x100 — understating the jump target race after race (JumpSim autopsy,
    /// 2026-09-05).
    function actionReward(
        QRaceEngine.Sim memory s, QRaceEngine.Car memory car, uint256 rank,
        uint16 lastTileIdx, uint16 tileIdx, bool hitWall, uint256 actionIndex, uint256 totalActions
    ) internal pure returns (int256 reward) {
        if (car.finished && actionIndex + 1 == totalActions) {
            if (rank == 0) reward += 100;
            else if (rank == 1) reward += 50;
            else if (rank == 2) reward += 25;
            reward += int256((100 * uint256(s.trk.fastest)) / totalActions);
        }
        if (hitWall) reward += -8;              // P1 (kinds 0/1/2); per-step (kind 3)
        uint8 tb = uint8(s.trk.tiles[tileIdx]);
        if (TileTable.isSticky(tb)) reward += -5;
        int256 delta = int256(uint256(uint8(s.trk.progress[tileIdx]))) - int256(uint256(uint8(s.trk.progress[lastTileIdx])));
        if (delta == 0) reward += -1;
        else if (delta < 0) {
            // D7: charge the progress of the tile we LEFT. The Rust charges the
            // ARRIVAL tile, which makes a forward+back oscillation net +1 — a
            // positive-reward cycle that brains provably lock onto (training
            // more made them worse). Measured: this restores monotonic
            // "train more -> race better", which the whole game loop rests on.
            int256 p = int256(uint256(uint8(s.trk.progress[lastTileIdx])));
            if (p < 1) p = 1;
            reward += -1 * p;
        } else {
            reward += int256(uint256(uint8(s.trk.progress[tileIdx]))); // distance * progress
        }
    }

    /// EVENT-REWARD lookup (L2 step 2a): the reward an EVENT CLASS contributes to
    /// step i, keyed off the per-race mode's event table (Sim.mode). This is the
    /// generalization of the shipped crateReward/hitReward seam — ONE lookup for
    /// both classes (research/l2-rules-as-data.md "EVENT-REWARD TABLE"):
    ///   - EV_SMASH (<- crateReward): a fire/contact crate removal. PAYEE_TEAM
    ///     pays every car the amount for EACH of the tick's smashes
    ///     (Sim.smashPerTick[i]); PAYEE_ACTOR pays only the smashing car
    ///     (Car.histCrate[i]). Mode-agnostic (coop-farming arms it in
    ///     FINISH_ORDER too).
    ///   - EV_HIT (<- hitReward): a deathmatch fire hit on a rival car, ACTOR-paid
    ///     (Car.histHit[i]).
    /// amount == 0 is the DISARMED early-out that keeps every legacy replay
    /// byte-exact (no fold, and the paired history array is never allocated). Step
    /// i == tick i for every still-racing car, so smashPerTick[i] aligns.
    /// Byte-exact with the old smashCredit(EV_SMASH) / hitCredit(EV_HIT).
    function eventReward(QRaceEngine.Sim memory s, QRaceEngine.Car memory car, uint256 i, uint8 ev) internal pure returns (int256) {
        int256 amt; uint8 payee; uint8[] memory hist; uint16[] memory team;
        if (ev == EV_SMASH) {
            amt = int256(s.mode.smashReward); payee = s.mode.smashPayee; hist = car.histCrate; team = s.smashPerTick;
        } else if (ev == EV_HIT) {
            amt = int256(s.mode.hitReward); payee = s.mode.hitPayee; hist = car.histHit; // team stays empty (ACTOR-only)
        } else if (ev == EV_HARVEST) { // L2 step 2b: plot harvest credit, TEAM per finding #41
            amt = int256(s.mode.harvestReward); payee = s.mode.harvestPayee; hist = car.histHarvest; team = s.harvestPerTick;
        } else { // EV_DELIVER (CARRY v1): drop-on-deposit credit, INDIVIDUAL per finding #47
            amt = int256(s.mode.deliverReward); payee = s.mode.deliverPayee; hist = car.histDeliver; team = s.deliverPerTick;
        }
        if (amt == 0) return 0;
        if (payee == PAYEE_TEAM) {
            return i < team.length ? amt * int256(uint256(team[i])) : int256(0);
        }
        return (i < hist.length && hist[i] != 0) ? amt : int256(0);
    }

    /// The P1 wall flag kinds 0/1/2 are paid with: the car's FINAL tick hitWall
    /// stamped on every step (the parity-locked Rust quirk) — EXCEPT in an
    /// EVENT_COUNT race (2026-09-30, research/dailies-difficulty.md §5.2). Event
    /// races run to maxTicks with no finish, so they routinely END on a wall bump
    /// (a car parked in a dead end), and P1 then charged -8 to EVERY step of the
    /// race — the pickup and the delivery included — at random from race to
    /// race. Measured on the W5 lane ladders (byte-exact JS engine, 24 Genesis
    /// NN buds, 2400 races): 20-21/24 certify with the stamp, 24/24 (48/48 at 48
    /// buds; tabular 12/12; W6 farm unchanged 12/12) without it. FINISH_ORDER /
    /// ELIMINATION races keep P1 byte-exact.
    function p1Wall(QRaceEngine.Sim memory s, QRaceEngine.Car memory car) internal pure returns (bool) {
        return car.hitWall && s.mode.winCondition != WIN_EVENT_COUNT;
    }

    /// CARRY PICKUP CREDIT (2026-09-30, research/dailies-difficulty.md §5): a
    /// DELIVERED item also credits the step that PICKED IT UP with half the
    /// deliver reward (ACTOR credit only). The pickup step is read back from the
    /// history — the last step j before the delivery whose observation is
    /// empty-handed while step j+1's carries the holding bit (hash bit 16, the
    /// HOLD sense) — so no new per-step storage. Hindsight, not a pickup bounty:
    /// an item that is never delivered pays nothing. Measured need: a side-lane
    /// item then a side-lane deposit is a two-step exploration chain (each ~4%
    /// at the 15% epsilon floor); with credit only on the drop, NN buds (shared
    /// weights) never learned the fork rungs in 1200 races.
    function pickupCredit(QRaceEngine.Sim memory s, QRaceEngine.Car memory car, uint256 len)
        internal
        pure
        returns (int256[] memory c)
    {
        int256 amt = int256(s.mode.deliverReward) / 2;
        if (amt == 0 || s.mode.deliverPayee == PAYEE_TEAM || car.histDeliver.length == 0) return c;
        c = new int256[](len);
        for (uint256 i = 1; i < len; i++) {
            if (car.histDeliver[i] == 0) continue;
            for (uint256 j = i; j > 0; j--) {
                if (car.histHash[j - 1] & QBrainLib.HOLD_BIT == 0 && car.histHash[j] & QBrainLib.HOLD_BIT != 0) {
                    c[j - 1] += amt;
                    break;
                }
            }
        }
    }

    /// S-DM2 DEFENSIVE credit (research/deathmatch.md #45): the dodge-tradeoff
    /// reward folded into step i, from the mode's hitPenalty. histDef[i] == 1
    /// (took a hit) charges -hitPenalty; == 2 (dodged an incoming hit) pays
    /// +hitPenalty. This is the signal that makes DODGE learnable — avoiding
    /// damage is worth exactly the damage avoided, so dodge is net-positive only
    /// when a hit was truly incoming, and the following stun (which records as a
    /// dodge step and can itself take -hitPenalty) back-presses over-dodging.
    /// Empty/0 off every path but an armed ELIMINATION race — byte-exact legacy.
    function defCredit(QRaceEngine.Car memory car, QRaceEngine.ModeSpec memory mode, uint256 i) internal pure returns (int256) {
        if (mode.hitPenalty == 0 || i >= car.histDef.length) return 0;
        uint8 d = car.histDef[i];
        if (d == 1) return -int256(mode.hitPenalty);
        if (d == 2) return int256(mode.hitPenalty);
        return 0;
    }

    /// contract.rs:1988-2092 — reverse pass, storage-first old value,
    /// storage-then-cache bootstrap, F1 fixed-point + half-away rounding
    function applyQUpdates(BrainStore.Brains storage b, QRaceEngine.Sim memory s, uint8[] memory order) internal {
        uint256 n = s.cars.length;
        for (uint256 c; c < n; c++) {
            // WRITE GATE (rules-module trust model): a car whose brain is bound
            // to a different rules version than the one this race ran under is
            // never trained. Legacy cars are all bound to v1 and v1 races mark
            // every car writable, so the v1 path trains everyone, as before.
            if (!s.writable[c]) continue;
            QRaceEngine.Car memory car = s.cars[c];
            uint256 rank;
            for (uint256 r; r < n; r++) if (order[r] == uint8(c)) { rank = r; break; }
            uint256 len = car.histLen;
            int256[] memory pc = pickupCredit(s, car, len); // empty off carry ACTOR races
            if (car.kind != 0) {
                // NN brain: same reverse walk, same rewards, TD steps applied
                // to the in-memory model, then one flat flush (vs one SSTORE
                // per newly-seen state on the tabular path).
                int256[10] memory qs10; // kinds 2-4 hybrid scratch (int256[out], out <= 10)
                int256[16] memory hs;
                uint256 qp;
                uint256 hp;
                assembly ("memory-safe") {
                    qp := qs10
                    hp := hs
                }
                uint256[] memory noNext;
                // GAS-OPT: step i's next-state columns are step i+1's own (the
                // reverse walk decoded them one iteration earlier; the decode is
                // pure and the kernels never write the list), decoded in place
                // into two alternating buffers (QBrainLib.activeInto ==
                // activeFrom) instead of a fresh list per step.
                uint256[] memory later;
                uint256[] memory bufA = new uint256[](27);
                uint256[] memory bufB = new uint256[](27);
                bool flip;
                int256 ret; // realised return (kind 3: the lower-bound JUMP target)
                bool evArmed = s.mode.smashReward != 0 || s.mode.hitReward != 0 || s.mode.harvestReward != 0
                    || s.mode.deliverReward != 0;
                for (uint256 ii = len; ii > 0; ii--) {
                    uint256 i = ii - 1;
                    bool terminal = i + 1 >= len;
                    int256 reward;
                    if (car.kind >= 3) {
                        // ALIGNED CREDIT (JumpSim root-cause fix, 2026-09-05):
                        // kinds 0/1/2 pay step i for step i-1's move (the ported
                        // Rust pairing — histTile is the PRE-move tile, so the
                        // (histTile[i-1] -> histTile[i]) delta is the PREVIOUS
                        // action's move). With every column training, the
                        // reverse-pass bootstrap washes that shift out; under a
                        // COLUMN MASK it becomes a credit hole for a relocating
                        // exclusive verb: JUMP's own +progress lands on the NEXT
                        // (masked-out) step and is discarded, while the jump
                        // step itself is paid for the preceding walk/bounce.
                        // Kind-3 therefore pays each action for its OWN
                        // transition (histTile[i] -> histTile[i+1], final
                        // position for the last step) with its TRUE per-step
                        // hitWall (histAct bit 7) instead of P1's final-flag
                        // stamp. Kind-3 is PORT-ONLY surface; kinds 0/1/2 stay
                        // byte-exact.
                        uint16 toTile = terminal
                            ? uint16(uint256(int256(car.y)) * s.trk.w + uint256(int256(car.x)))
                            : car.histTile[i + 1];
                        reward = actionReward(
                            s, car, rank, car.histTile[i], toTile,
                            car.histAct[i] & 0x80 != 0, i, len
                        );
                    } else {
                        uint16 lastTileIdx = i == 0
                            ? uint16(uint256(int256(car.y)) * s.trk.w + uint256(int256(car.x)))
                            : car.histTile[i - 1];
                        reward = actionReward(s, car, rank, lastTileIdx, car.histTile[i], p1Wall(s, car), i, len);
                    }
                    // GAS-OPT: every event reward is 0 when its amount is
                    // (eventReward's own early-out), so a race with no armed
                    // event pays none of the four lookups
                    if (evArmed) {
                        reward += eventReward(s, car, i, EV_SMASH);   // race-scoped crate credit
                        reward += eventReward(s, car, i, EV_HIT);     // deathmatch hit credit
                        reward += eventReward(s, car, i, EV_HARVEST); // L2 step 2b plot harvest credit
                        reward += eventReward(s, car, i, EV_DELIVER); // CARRY v1 deposit credit
                    }
                    if (pc.length != 0) reward += pc[i];          // CARRY pickup (hindsight) credit
                    if (s.mode.hitPenalty != 0) reward += defCredit(car, s.mode, i); // S-DM2 dodge/took-hit credit
                    uint256[] memory active = flip ? bufB : bufA;
                    flip = !flip;
                    QBrainLib.activeInto(car.histHash[i], car.histExt[i], active);
                    uint256[] memory nextActive = terminal ? noNext : later;
                    later = active;
                    if (car.kind == 1) {
                        QBrainLib.trainStepLinear(car.model, active, car.histAct[i], reward, terminal, nextActive, s.cfg.alphaPpm);
                    } else {
                        // kinds 2-4: the packed-W1 hybrid kernel (QBrainLib
                        // .trainStepP == trainStepMLP / MLP9 / MLP10 byte for byte)
                        uint8 act = car.kind == 2 ? car.histAct[i] : car.histAct[i] & 0x0F;
                        if (car.kind == 3) ret = QBrainLib.returnStep(reward, terminal, ret);
                        QBrainLib.trainStepP(
                            car.modelW, car.model, car.kind, active, act, reward, terminal, nextActive,
                            s.cfg.alphaPpm, qp, hp, s.cfg.nnTrainMask, ret
                        );
                    }
                }
                if (car.kind == 1) QBrainLib.flush(b.nnW[car.id], car.model, car.kind);
                else QBrainLib.flushP(b.nnW[car.id], car.modelW, car.model, car.kind);
                continue;
            }
            for (uint256 ii = len; ii > 0; ii--) {
                uint256 i = ii - 1;
                uint32 hash = car.histHash[i];
                uint8 action = car.histAct[i];
                uint16 lastTileIdx = i == 0
                    ? uint16(uint256(int256(car.y)) * s.trk.w + uint256(int256(car.x))) // mirrors contract.rs:2010-2013 (final tile)
                    : car.histTile[i - 1];
                int256 reward = actionReward(s, car, rank, lastTileIdx, car.histTile[i], p1Wall(s, car), i, len);
                reward += eventReward(s, car, i, EV_SMASH);   // race-scoped crate credit
                reward += eventReward(s, car, i, EV_HIT);     // deathmatch hit credit
                reward += eventReward(s, car, i, EV_HARVEST); // L2 step 2b plot harvest credit
                reward += eventReward(s, car, i, EV_DELIVER); // CARRY v1 deposit credit
                if (pc.length != 0) reward += pc[i];          // CARRY pickup (hindsight) credit

                uint256 wcur = b.qTable[car.id][hash]; // Lever 2: single SLOAD (value + seen)
                int8[4] memory q = (wcur & Q_SEEN_BIT != 0) ? _unpackQ(wcur) : emptyQ(); // storage-first (contract.rs:2022)
                int256 oldValue = q[action];
                int256 nextMax = 0;
                if (i + 1 < len) {
                    uint32 nh = car.histHash[i + 1];
                    int8[4] memory nq;
                    uint256 wn = b.qTable[car.id][nh];
                    if (wn & Q_SEEN_BIT != 0) nq = _unpackQ(wn);
                    else {
                        uint256 ci = cacheFind(car, nh);
                        if (ci != type(uint256).max) nq = _unpackQ(car.cacheQ[ci]);
                    }
                    nextMax = nq[0];
                    for (uint256 k = 1; k < 4; k++) if (nq[k] > nextMax) nextMax = nq[k];
                }
                // Q(s,a) <- Q + alpha * (r + gamma*maxQ' - Q), rounded half-away
                int256 new1e6 = oldValue * 1e6
                    + (int256(uint256(s.cfg.alphaPpm)) * (reward * 1e6 + GAMMA_PPM * nextMax - oldValue * 1e6)) / 1e6;
                int256 rounded = (new1e6 + (new1e6 >= 0 ? int256(500_000) : int256(-500_000))) / 1e6;
                if (rounded > MAX_Q) rounded = MAX_Q;
                if (rounded < MIN_Q) rounded = MIN_Q;
                q[action] = int8(rounded);

                if (wcur & Q_SEEN_BIT == 0) b.qStates[car.id].push(hash); // first sight of this state
                b.qTable[car.id][hash] = _packQ(q);
                // keep the cache consistent for subsequent bootstrap reads
                uint256 ci2 = cacheFind(car, hash);
                if (ci2 != type(uint256).max) car.cacheQ[ci2] = _packQ(q);
                else { car.cacheHash[car.cacheLen] = hash; car.cacheQ[car.cacheLen] = _packQ(q); car.cacheLen++; }
            }
        }
    }

    function emptyQ() internal pure returns (int8[4] memory q) {}
}
