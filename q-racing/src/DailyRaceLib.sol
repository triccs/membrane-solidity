// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {QRaceEngine} from "./QRaceEngine.sol";
import {WorldRegistry, ModeCfgLib, MS_WIN_EVENT_COUNT, MS_WIN_ELIMINATION, MS_EV_DELIVER} from "./WorldRegistry.sol";

/// @title DailyRaceLib — the world / community daily race (dailies v2)
/// @notice USERS: CommunityLoops.claimDaily (head-to-head, pot-paid ghost
///         tier), WorldLoops.claimDaily (SOLO: withGhost=false) and
///         WorldLoops.settleDailyWager (head-to-head; owner ruling 2026-09-29
///         moved the campaign ghost race into a BYTES wager seeded by a future
///         blockhash, so its seed is NOT the block-stable daily seed — the
///         retry/replay notes below apply to the community daily only).
///         PocketGP's shared daily (PocketGP._runDaily) for any world: the bud
///         races the world's GHOST head-to-head on the day's maze, CONTACT ON
///         (legacy contention), D17 Lane Blotto duels, bud eps 4 (production
///         nerves) vs ghost eps 3 (PocketGP's daily ghost base, 3 + weather;
///         worlds have no weather). noLearnMask 3 freezes BOTH duel brains:
///         the ghost is shared by every player (a daily race must never mutate
///         it — player B must face the same ghost as player A) and the bud's
///         duel brain stays fixed so a retry replays the identical race (the
///         seed is block-stable; only training the bud changes the outcome).
///         training=false already freezes both movement brains.
///
///         Scoring (per the world's ModeSpec):
///           FINISH_ORDER  base = finish;  ghost tier = finish AND rank 0
///           ELIMINATION   base = finish (legacy); ghost tier = rank 0 (outlast it)
///           EVENT_COUNT   base = >= 1 tallied event (car 0);
///                         ghost tier = STRICTLY more events than the ghost;
///                         DELIVERY also wins an equal non-zero count when
///                         done first (rank 0 — per-car items, 2026-09-30)
///         No ghost (solo): base only. The solo cfg is byte-identical to the
///         pre-v2 daily cfg (WorldLoops.claimDaily / CampaignLib.trialCfg).
library DailyRaceLib {
    uint8 internal constant BUD_EPS = 4;
    uint8 internal constant GHOST_EPS = 3;

    function raceCfg(uint32 seed, uint16 maxTicks, bool withGhost, bool anyNN, WorldRegistry.ModeSpec memory m)
        internal
        pure
        returns (QRaceEngine.RaceCfg memory cfg)
    {
        cfg.raceEps = new uint8[](withGhost ? 2 : 1);
        cfg.raceEps[0] = BUD_EPS;
        if (withGhost) {
            cfg.raceEps[1] = GHOST_EPS;
            cfg.duelGame = 1;    // D17 Lane Blotto (PocketGP._runDaily)
            cfg.noLearnMask = 3; // freeze both duel brains (shared ghost, replayable retries)
        }
        cfg.maxTicks = maxTicks;
        cfg.nnExtInputs = anyNN;
        cfg.seed = seed;
        cfg = ModeCfgLib.applyMode(cfg, m);
    }

    /// Car `idx`'s tally of an EVENT_COUNT class in `runner`'s last race
    /// (CampaignLib.eventTally generalized past car 0).
    function tallyOf(QRaceEngine engine, address runner, uint8 eventClass, uint256 idx)
        internal
        view
        returns (uint32)
    {
        uint16[] memory v;
        if (eventClass == MS_EV_DELIVER) (, v) = engine.getLastRaceCarry(runner);
        else v = engine.getLastRaceHarvest(runner);
        return v.length > idx ? uint32(v[idx]) : 0;
    }

    function score(
        QRaceEngine engine,
        address runner,
        WorldRegistry.ModeSpec memory m,
        uint8 rank,
        bool fin,
        bool withGhost
    ) internal view returns (bool achieved, bool beatGhost) {
        if (m.winCondition == MS_WIN_EVENT_COUNT) {
            uint32 mine = tallyOf(engine, runner, m.winEventClass, 0);
            achieved = mine != 0;
            uint32 theirs = tallyOf(engine, runner, m.winEventClass, 1);
            // DELIVERY (per-car items, 2026-09-30): an equal non-zero count is
            // decided by the engine's delivery rank (done first = fewer steps);
            // harvest keeps "strictly more" (shared plots).
            beatGhost = withGhost
                && (mine > theirs || (m.winEventClass == MS_EV_DELIVER && mine == theirs && mine != 0 && rank == 0));
        } else if (m.winCondition == MS_WIN_ELIMINATION) {
            achieved = fin;
            beatGhost = withGhost && rank == 0;
        } else {
            achieved = fin;
            beatGhost = withGhost && fin && rank == 0;
        }
    }
}
