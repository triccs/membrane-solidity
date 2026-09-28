# Factions — the game's first team layer (design memo v1, 2026-09-28)

Owner direction (2026-09-28, after reviewing factions-world.md v1):
1. **Be additive.** There are NO team-based components anywhere in the game
   yet. Factions are the first team layer and must ADD to the existing loops
   (campaign worlds, community worlds, Inverted Ghost, dailies, tournaments,
   breeding) — not compete with them.
2. **General-purpose factions.** Players create and join factions
   independently of any battle world. A faction is a social/grouping
   primitive usable across the game. The battle world
   (research/factions-world.md) is ONE consumer of it.

**Status: DESIGN ONLY.** Tags as in the house style: MEASURED (finding/test),
CODE (file:line, as of 2026-09-28 — another lane is editing contracts, re-grep
before quoting), ASSUMED (unmeasured).

---

## 1. What "no team components yet" means today (CODE)

| Surface | Grouping unit today | Team anything? |
|---|---|---|
| PocketGP (pets, care, dailies, Ghost) | wallet | no |
| Standings (per-tier boards) | "One row per player" (Standings.sol header) | no |
| WorldCampaign / WorldLoops | wallet x world x slot | no — SOLO (coop-farming.md:137-140) |
| CommunityCampaign / CommunityLoops | wallet x world x slot; bud ids keccak("CC.bud", player, world, slot) (CommunityCampaign.sol:263-264) | no |
| InvertedGhost | curriculum AUTHOR + certifying PLAYER, 50/50 (inverted-ghost.md §4) | a 2-address split, not a team |
| WagerEscrow tournaments | one entrant = one wallet + one car | no |
| Breeding (stud market) | pet owner | no |
| Engine | race; "TEAM" payee = every car in the race (QRaceEngine.sol:484-487); teams[] reserved, unbuilt (QRaceRunner.sol:98-102) | no first-class team |

So a Faction is a genuinely new primitive. Nothing has to be migrated, and
nothing existing needs to know about it until it opts in.

---

## 2. The Faction primitive (`Factions.sol`, new, standalone)

### 2.1 Principles

- **Gas only.** Creating, joining and leaving cost no fee (owner D1: faction
  battle deployment is gas-only; ruling 4, l2-rules-as-data.md:587: no entry
  costs for modes/worlds). A faction by itself grants NOTHING of value — no
  mint, no pot, no discount — so it needs no fee-based sybil gate. Every
  value-bearing consumer brings its own gate (the standing rule: "Any faucet
  later wired to community worlds must bring its own sybil gate",
  DEV-NOTES.md:371).
- **Membership is a fact, not an asset.** Non-transferable, not an NFT, no
  faction token, no faction treasury in v1 (custody of pooled money is a
  capital-loss surface we do not need yet).
- **Minimal on-chain, rich off-chain.** The chain records who is in which
  faction, since when, in what role. Names, emblems, chat, diplomacy,
  recruiting live off-chain / in the indexer.
- **Standalone and read-mostly.** Consumers only READ it (`factionOf`,
  `memberSince`, `roleOf`). No existing contract has to write to it.

### 2.2 State

```
struct Faction {
    address founder;        // exactly one; transferable to a member
    uint64  createdAt;
    uint16  members;        // <= MAX_MEMBERS
    uint8   joinPolicy;     // 0 OPEN, 1 INVITE
    bytes32 tag;            // short display tag; NOT unique on-chain (id is identity)
}
uint32 public factionCount;                       // id 0 = "no faction"
mapping(uint32 => Faction) factions;
mapping(address => uint32) public factionOf;      // ONE faction per wallet (D-F1)
mapping(address => uint64) public memberSince;    // join timestamp
mapping(address => uint8)  public roleOf;         // 0 MEMBER, 1 OFFICER, 2 FOUNDER
mapping(address => uint64) public leftAt;         // for the rejoin cooldown
mapping(uint32 => mapping(address => bool)) public invited;
```

### 2.3 Operations (all gas-only)

| Op | Who | Rule |
|---|---|---|
| `create(tag, joinPolicy)` | wallet with no faction and past cooldown | caller becomes FOUNDER; a solo player is a faction of one |
| `invite(addr)` / `revoke` | OFFICER+ | INVITE policy only |
| `join(id)` | wallet with no faction, past cooldown | OPEN, or invited |
| `leave()` | any member | founder must transfer first unless last member (then faction is dormant) |
| `kick(addr)` | OFFICER+ (not the founder; officers cannot kick officers) | kicked wallet gets the same cooldown |
| `setRole(addr, role)` | FOUNDER | <= MAX_OFFICERS officers |
| `transferFounder(addr)` | FOUNDER | to a current member |
| `setJoinPolicy` | FOUNDER | |

Events for every change (`Joined`, `Left`, `Kicked`, `RoleSet`, ...) so the
indexer can build history without extra storage.

### 2.4 Anti-sybil and anti-mercenary (no fees)

- **Nothing to farm.** Membership mints nothing. An empty or sybil faction is
  inert, like an unused world id ("a registry entry with no wager volume is
  inert", l2-rules-as-data.md fee-removal note).
- **Rejoin cooldown** (e.g. 7 days after leave/kick) + **`memberSince`
  snapshots**: consumers count a member only if `memberSince <= eventLock`.
  That stops a wallet hopping into the winning faction just before a
  tournament or an epoch.
- **Consumers count PETS, not wallets.** Any faction score is built from
  certified pets / real race results, which already cost training races plus
  the 1 USDC bud fee (DEV-NOTES.md:320). A sybil wallet with no certified
  pets adds nothing.
- **MAX_MEMBERS** (e.g. 50) bounds per-faction iteration in any consumer and
  stops one mega-faction swallowing a leaderboard. (D-F2.)

### 2.5 Explicitly NOT in v1

Faction treasury, faction-owned funds, faction taxes, on-chain alliances,
on-chain votes, faction NFTs, unique names. Each is a later add behind a
concrete consumer that needs it.

---

## 3. Where factions plug into existing loops (the additive map)

Ordered cheapest first. "Zero-touch" means the existing contract is not
edited: the indexer joins its existing events with `factionOf`.

| # | Existing loop | Faction addition | Contract change | Team play? |
|---|---|---|---|---|
| H1 | Standings boards, daily finishers, W6/W5 event tallies | **Faction leaderboards**: best time per member, dailies achieved per week, certifications per world | ZERO-TOUCH (indexer over NewRecord / claim events) | aggregate |
| H2 | CommunityLoops / WorldLoops dailies | **Faction streak**: days on which >= K members achieved a daily | ZERO-TOUCH | aggregate |
| H3 | Inverted Ghost | **Faction race to fell a ghost**: entries attributed to the author's faction; board "first faction to certify". Payout unchanged (50/50 author/certifier, inverted-ghost.md §4) | ZERO-TOUCH (attribution via `factionOf(author)` at the certification block) | yes — members split curriculum vs budding work |
| H4 | CommunityCampaign / WorldRegistry | **Faction curricula**: an officer attributes a community world they created to the faction (`attributeWorld(worldId)`, stored in Factions, checked against the registry creator). Worlds stay public — shared curricula, not private ones | Factions only | yes — shared teaching |
| H5 | Breeding stud market | **Faction stud list**: filter of members' listings; optional member price is a LATER Breeding edit | ZERO-TOUCH for the list | light |
| H6 | WagerEscrow tournaments | **Faction-vs-faction brackets**: a tournament flag `entrantFaction` (only members at lock may enter) and a FACTION standings view = sum of member placings. Entry costs are allowed here (ruling 4: entry costs exist only in wagered tournaments) | WagerEscrow: one optional gate at `enterTournament` (WagerEscrow.sol:605) | yes |
| H7 | **Free co-op venue** (does not exist: coop-farming.md:139) | **Faction co-op races**: up to 8 member pets on W6 Farm / W5 Delivery content, team-sum EVENT_COUNT, free. This is the missing free co-op home, and it is the battle world's MVP race loop without persistence | new `FactionVenue` (engine caller) | YES — the first real team race |
| H8 | Faction battle world | persistent regions, food, claims, raids (research/factions-world.md) | new, consumer | YES |
| H9 | PocketGP hunger | world food -> pet satiation (only if hunger survives; factions-world.md §3.2) | PocketGP edit (D2 branch H) | — |

**Why this is additive, not competitive** (the per-loop argument):
- Campaign/community worlds become MORE valuable: every role in team play is
  certified there (factions-world.md §1.3). Factions create demand for
  curricula; they supply none of their own.
- Inverted Ghost gains a team dimension with no rule change (H3).
- Dailies gain a reason to log in for someone else (H2).
- Tournaments gain faction brackets (H6) using the existing escrow.
- Breeding gains a natural buyer group (H5).
- Team RACES exist only in H7/H8, which are new venues — no existing mode's
  rules change. A player who ignores factions sees no difference.

### 3.1 Cheapest team play inside existing modes (engine view)

- **Team-sum EVENT_COUNT already exists** (`winEventTeam`, WorldRegistry
  ModeSpec; W6 is registered with `winEventTeam = TRUE`, coop-farming.md W6
  section). A race of pets from ONE faction is a team race today — the engine
  only lacks sides WITHIN a race. So faction-vs-environment co-op (H7) needs
  no engine work.
- **Faction-vs-faction inside one race** needs sides: team payee per side,
  team-sum per side, friendly-fire mask. That is the reserved CAR/ENTITY
  PARAMS `teams[]` row (l2-rules-as-data.md "The four tables" item 4), built
  as a v2 rules module (factions-world.md §4.3, G1). Until then, FvF is done
  by BRACKETS (H6) or by separate races compared by score.
- **Credit default stays INDIVIDUAL** (owner ruling 2026-09-06 post-#47):
  team credit free-rides on open geometry. A faction score is computed by the
  consumer from per-car tallies, not by paying the engine's TEAM payee.

---

## 4. On-chain vs off-chain

| On-chain (Factions.sol) | Off-chain (indexer / app) |
|---|---|
| membership, `memberSince`, role, join policy, invites, cooldowns | names, emblems, descriptions, chat |
| world attribution (H4) | leaderboards H1-H3 (derived) |
| read by WagerEscrow gate (H6), FactionVenue (H7), battle world (H8) | alliances/diplomacy (battle world may later add an on-chain `ally` flag, factions-world.md §4.1) |

---

## 5. Phases and gates

- **F0 — primitive.** Factions.sol + tests. GATE (correctness, pre-stated):
  invariants hold under a fuzz handler — one faction per wallet; members count
  == number of wallets mapping to it; exactly one founder per non-dormant
  faction; no rejoin inside the cooldown; `memberSince` monotone per stint.
- **F1 — zero-touch boards (H1-H3, H5).** Indexer only. GATE (product,
  ASSUMED threshold, owner may reset): within 4 weeks of launch >= 20% of
  wallets with a certified bud are in a faction of >= 2. If < 5%, factions are
  not wanted as a social layer — stop before H6-H8 contract work.
- **F2 — free co-op venue (H7).** FactionVenue on W6 content, up to 8 member
  pets, team-sum. GATE (sims, pre-stated): on a 4-lane W6-style field, 4
  W6-certified member farmers under ACTOR credit harvest >= 3.0x one farmer's
  mean, and no pet's share falls below 10% in >= 80% of races (no pile-up /
  free-rider collapse, the #47 failure modes). If < 2x, the field geometry is
  wrong for multi-pet play: redesign content before any battle world.
- **F3 — faction brackets (H6).** GATE: a faction bracket settles
  bit-identically to the same entrants in an ungated bracket (the gate only
  filters entry; WagerEscrowChunked referee).
- **F4 — battle world** (factions-world.md phases).

---

## 6. Open owner decisions (factions primitive)

- **D-F1 One faction per wallet** (recommended: simplest attribution,
  mercenary-proof) vs one per context (a tournament faction and a battle
  faction).
- **D-F2 MAX_MEMBERS / MAX_OFFICERS** (proposed 50 / 5) and the **rejoin
  cooldown** (proposed 7 days).
- **D-F3 Faction-owned community worlds (H4)**: attribution only (recommended)
  vs member-only budding (private curricula — cuts against the open
  Workshop/IG model).
- **D-F4 Faction treasury** — recommended NOT in v1; revisit only if a
  consumer needs pooled funds (e.g. faction tournament entry pooling).
- **D-F5 WagerEscrow faction gate (H6)** — approve the one-line entry gate
  on the escrow (it is a value-bearing contract; change-control review).
