# Campaign Trials with neural-net starters (W1 + W2, 2026-09-29, MEASURED)

Owner rulings 2026-09-29: (1) **all three Genesis starter lines must be able
to certify W1** — the last measurement had the ring-ace and balanced lines at
0 on W1's Trial; (2) **fix W2 Venturi's luck hole** — one-rung venturi
memorizers passed W2's 600 bar 40/40 on 9/10 seeds. Owner priority: build
around NEURAL-NET brains (kind 2, the Genesis kind); every primary number
below is the real product path with NN brains:

    founder (script/data/genesis-stars.json)
      -> Genesis.mintStarter      (a bud: breedBrains mutate 15, inherit 100)
      -> WorldCampaign.budFromPet (a bud of the starter: same op)
      -> WorldCampaign.train      (CampaignLib.trainCfg from lifetime race 0)
      -> WorldCampaign.trial      (8 races, eps 4, DNF 100)

(engine-direct in the harnesses, with the exact cfgs the contracts build —
CampaignLib pins them to WorldCampaign's inline copies.)

Harnesses (sims profile): `test/W1StarterLineSim.t.sol`,
`test/W2StarterLineSim.t.sol`; certified W1 brains for the W2 arms in
`test/fixtures/w1-cert-nn.json`. Offline tools: a Python twin of the engine's
solo race for frozen NN (QBrainLib Q8.8 forward + toQRow + stateHash/
nnObserve Tier A) and tabular brains, plus a twin of `breedBrains` for kind
2; validated against on-chain means (founder and bud profiles on all 12 W1
tracks agree to within race noise, e.g. ladder bud T6 557 vs 523 on chain,
ring bud venturi 248 vs 207-280). Weight dumps (`NNW|`/`Q|` lines) let the
emulator screen candidate trials against every trained arm without
re-training.

## 1. W1: why the ring and balanced lines were "locked out"

### 1.1 Pre-registration (W1)

- Arms: NN buds of each line on the product path, >= 5 seeds (ran 10);
  controls: BLIND (blank NN) and single-rung memorizers (blank NN, 2400
  races on ONE W1 rung: ROOKIE, 1J, 3J, pool 8J, venturi A), 5 seeds x 40
  Trial attempts.
- PASS: each line certifies on >= 90% of seeds within 40 Trial attempts;
  memorizer/blind passes ~0.

### 1.2 Diagnosis (measured)

1. **The earlier "0" was a FROZEN measurement.** §11 of inverted-ghost.md
   ground Genesis buds without any training. Frozen, the lines are what they
   were bred for: ladder buds 400-590 on every W1 ladder (15/16 double-bud
   seeds pass T6 at 700, emulated), ring buds 200-310 on venturi and
   860-1000 on ladders, balanced buds 700-1000 everywhere. A ring or balanced
   bud has no W1 ladder skill until it is trained.
2. **The registered-curriculum player that trains everything fails for NN.**
   "Trial-as-you-go" on all 11 rungs (ROOKIE/1J/3J gated on the WEAK probe —
   mean < 100, i.e. one finish in 8 — then the 8 later rungs round-robin in
   40-race blocks, a Trial after every sweep): ring 0/2, balanced 0/2 after
   ~5,300 races and 20 attempts each (every Trial mean 1000); ladder 2/2
   (one frozen, one only at attempt 20 after 5,520 races).
   Emulator on the dumps shows why — **catastrophic interference**: an NN
   bud masters only the rung it trained last (after a ROOKIE block rookie
   591 and every ladder 1000; after a venturi block venturi 208 and every
   ladder 1000). A sweep ends on venturi B, so every Trial met a venturi
   brain. Ladder-pool-only rotation (1440 races) and 6J-only training (800
   races) never taught any line (or a blank NN) the ladders at all; the
   ladder founder's bud lost its transfer in the first 40-race block
   (416 -> 1000; finding #19's eps-90 restart).
3. **The research recipe works for every line.** neural-brain-v1 #11-#13's
   gated curriculum — ROOKIE -> 1J -> 3J, each in 40-race blocks until the
   STRICT probe (8/8 greedy finishes; caps 600/600/800), rebirth (a fresh
   bud of the same starter = re-imprint) when ROOKIE + 1J have not gated
   within 480 races, then Trial; if it fails, one more 40-race 3J block and
   re-Trial (<= 3 rounds) before the next life:

   | line (10 seeds, <= 9 lives, <= 40 attempts) | certified (T6, bar 700) | attempts to certify | training races |
   |---|---|---|---|
   | ladder | **10/10** | 1 (frozen) | 0 |
   | ring | **10/10** | 2 (8 seeds), 4 (2) | 160-1000 |
   | balanced | **10/10** | 2 (6), 3, 4 (2), 6 | 480-760 |
   | blank NN (reference) | 10/10 | 2-10 | 200-1160 |

   The bare 7J ladder (T0) measured in the same runs: 10/10 every line.

So the lockout was the curriculum PROTOCOL meeting NN interference, not the
Trial geometry or the starter lines: W1's first three rungs, raised with a
graduation probe, certify every line. Nothing in W1's content had to change;
the protocol is now the documented player path (runbook) and a UI hint is an
owner follow-up (a "graduated 8/8" badge per rung is the missing signal —
WorldCampaign exposes no probe; the UI would run it as an eval-only call).

### 1.3 Luck controls (NN, T6 bar 700, 5 seeds x 40 attempts)

| arm | seeds certifying | attempts passing | best mean |
|---|---|---|---|
| BLIND | 0/5 | 0/200 | 1000 |
| MEM ROOKIE | 0/5 | 0/200 | 1000 |
| MEM 1J | 0/5 | 0/200 | 1000 |
| MEM pool 8J | 0/5 | 0/200 | 1000 |
| MEM venturi A | 0/5 | 0/200 | 767 |
| **MEM 3J** | **3/5** | 3/86 (stops at the first pass) | 531 |

**Owner flag — the 3J rung is a complete lesson for an NN.** A blank NN
trained only on 3J certifies T6 on 3 of 5 seeds. It is not luck: the
emulator on 8 x 12 checkpoint dumps shows every brain is bimodal on T6 — a
checkpoint passes 7-8 of 8 emulated attempts or ~0 (only 5 of ~90 failing
checkpoints ever pass one attempt at 700) — and ~25% of 3J checkpoints are
"passing" brains, exactly the state the curriculum certifies in (every
curriculum-certified brain has FORGOTTEN ROOKIE: 30/30 score 1000 on it at
certification; 1J and 3J are kept). An NN's observation is local, 3J holds
every local ladder observation, and the NN generalizes the 4-cell lead-in
corridor. No lead-in variant screened separates them (L = 2/4/6, a 2-row
drop, a mirrored corridor: the curriculum and the 3J memorizer pass and fail
the same variants). The TABULAR luck-proofing of §11 is unaffected (48
tabular memorizers 0/1920).

## 2. W2: the luck hole was a duplicated track

### 2.1 Root cause

`_buildVenturi(salt)` draws only 2 x 3 layouts (goo on the top or bottom
half of the east inner lane x start row 5/6/7). Salts 0x0A, 0x0B and 0x0C
all draw goo-top / start row 6, so **the registered W2 Trial (0x0C) was
byte-identical to rungs 0x0A and 0x0B**; the "never a rung" guard compares
track ids, not tiles. A one-rung venturi memorizer was simply re-running its
own rung.

### 2.2 Candidates

`WorldBuilder.buildVenturiRows(tm, gooMask, sy)` paints the east inner-lane
goo explicitly (bit k = row 2 + k): OLD = 0x00F (the old Trial = rung A),
MIX = 0x183 (rows 2-3 and 9-10), BOTH = 0x1EF, NONE = 0, TOP7 = 0x00F with
start row 7; plus an offline sweep of all 512 masks x 3 start rows.
(W2 section continues below with the measured tables.)
