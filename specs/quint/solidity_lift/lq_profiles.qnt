// specs/quint/solidity_lift/lq_profiles.qnt
//
// Solidity-port-only LiquidationQueue cross-asset PROFILE system, per the
// deployment-vault honey-pot design record (docs/DEPLOYMENT-VAULT-HONEYPOT-
// DESIGN.md §A9, rulings HP-50 / HP-51 / HP-52 / HP-52b / HP-53, and the
// settled-only discipline of HP-38c) and the §A11 parameter pins.
//
// WHAT THIS MODELS
// ----------------
// A liquidation "slot" is a (collateral asset, premium tier) pair. Bidders
// commit CDT to slots; a liquidation event on a slot consumes CDT from the
// bidders sitting there, in exchange for discounted collateral. There are two
// participant classes:
//
//   * NATIVE single-leg bidders (HP-53): a plain bidder on ONE (asset,tier).
//     They live in the tier's native aggregate pool — one update per event,
//     UNCAPPED, and EXEMPT from the registry and from displacement. A native
//     bidder can never be evicted. Modeled as `nativePool[slot]`.
//
//   * PROFILE participants (HP-50/52): one deposit (shared principal) backs
//     MULTIPLE assets' queues simultaneously via per-asset tier elections
//     ("legs"). Double-dipping is intended — the same principal is committed
//     in full to every one of its active legs. A liquidation on ONE leg
//     depletes the shared principal, which must shrink the profile's depth on
//     ALL its OTHER legs too (HP-50's hard core: cross-set lazy depletion).
//     The design RULES eager cross-tier updates over a per-slot registry
//     bounded by a CODE CONSTANT C (HP-52b), so `belief[slot]` is patched on
//     every touched slot inside the same event.
//
// ESCROW (HP-51): profile principal is PHYSICAL (direct LQ depositor holds
// real CDT) or VIRTUAL (transmuter-backed — the CDT stays in the transmuter
// pot and the LQ holds a claim). A virtual fill is serviced from the pot and
// conservatively clamped to `pot x usableFraction` (HP-47), re-queried at fill
// — a swap-drained pot deflates the bid gracefully (partial fill, never a
// phantom fill). Physical single-purposes the capital; virtual multi-uses it.
//
// DISPLACEMENT-BY-SIZE (HP-52b): a slot holds at most C registered profile
// legs. A newcomer that outgrows the smallest incumbent displaces it: the
// incumbent's leg on that slot PAUSES (frozen principal snapshot, zero depth
// contribution, all other legs and tranche roles untouched); it lazily
// re-enters on a later touch when room reopens. The registry DEDUPES — one
// profile per unique election combo. C is empirical (HP-54 gas profiling;
// pinned 32 provisional in §A11) — modeled here at C=2 so displacement bites
// inside the tiny state space.
//
// THE LOAD-BEARING INVARIANT (HP-50, verbatim intent):
//   the queue must NEVER believe it has more consumable CDT than exists.
//   Understatement is safe (bids under-fill); overstatement is queue
//   insolvency. This is enforced along two independent seams, deliberately
//   kept distinct (see the invariant block):
//     (a) DEPTH seam — `belief[slot]` never exceeds the true committed depth
//         at that slot (the eager cross-asset update keeps the two equal;
//         a missed cross-leg patch would leave belief stale-high = overstate).
//     (b) CDT seam — total CDT ever paid out by fills never exceeds the CDT
//         that ever existed to pay it (physical deposits + pot funding),
//         with the virtual pot clamp (HP-51) keeping `pot >= 0`.
//
// There is NO Rust analogue for this surface — it is PORT-ONLY (N4). The
// module lives only on the Solidity side (drift.yml forbids solidity_lift/ in
// membrane-core). It mirrors the intended LiquidationQueue profile accounting;
// there is no committed .sol yet (W3 implementation follows this gate).
module lq_profiles {
  type Asset  = str
  type Tier   = int
  type ProfId = str
  type Slot   = (Asset, Tier)

  // ================================================================
  // Parameters (mirror §A11 pins; scaled down for the model)
  // ================================================================
  pure val C: int = 2                 // per-slot registry cap (HP-52b; real code constant, pinned 32 provisional)
  pure val USABLE_NUM: int = 80       // HP-47 usable fraction of the pot for virtual fills
  pure val USABLE_DEN: int = 100

  pure val ASSETS: Set[Asset] = Set("BTC", "ETH")
  pure val TIERS:  Set[Tier]  = Set(1, 2)
  pure val SLOTS:  Set[Slot]  = tuples(ASSETS, TIERS)

  // ================================================================
  // State
  // ================================================================
  // --- profile registry (ground truth) ---
  var registered:    Set[ProfId]                    // profiles that exist
  var profLegs:      ProfId -> (Asset -> Tier)       // per-asset tier elections (the combo)
  var profPrincipal: ProfId -> int                   // shared principal (frozen while a leg is paused)
  var profEscrow:    ProfId -> str                   // "PHY" | "VIRT"
  var profPaused:    ProfId -> Set[Asset]            // displaced legs (HP-52b): paused, snapshot frozen

  // --- the queue's stored belief about consumable depth per slot ---
  var belief:        Slot -> int                     // what the queue would size a fill against
  var nativePool:    Slot -> int                     // native single-leg aggregate (HP-53, uncapped)

  // --- virtual escrow backing (HP-51) ---
  var pot:           int                             // transmuter pot CDT available to back virtual bids

  // --- conservation counters (the CDT seam) ---
  var physIn:        int                             // cumulative physical CDT deposited (profiles + native)
  var potFunded:     int                             // cumulative CDT funded into the pot
  var physConsumed:  int                             // cumulative physical CDT paid out by fills
  var potDrawn:      int                             // cumulative pot CDT paid out by virtual fills
  var cdtFilled:     int                             // cumulative CDT delivered by all fills

  // ================================================================
  // Pure helpers
  // ================================================================
  pure def minI(x: int, y: int): int = if (x < y) x else y

  pure def bget(m: Slot -> int, k: Slot): int =
    if (m.keys().contains(k)) m.get(k) else 0

  pure def pausedOf(m: ProfId -> Set[Asset], q: ProfId): Set[Asset] =
    if (m.keys().contains(q)) m.get(q) else Set()

  // Registered profiles with an ACTIVE (non-paused) leg electing (a, t).
  // Takes the pause map explicitly so the registration fold can pass an
  // evolving copy while displacement is being resolved.
  pure def activeOn(reg: Set[ProfId], legs: ProfId -> (Asset -> Tier),
                    pausedM: ProfId -> Set[Asset], a: Asset, t: Tier): Set[ProfId] =
    reg.filter(q =>
      legs.get(q).keys().contains(a)
        and not(pausedOf(pausedM, q).contains(a))
        and legs.get(q).get(a) == t)

  pure def principalSum(prin: ProfId -> int, s: Set[ProfId]): int =
    s.fold(0, (acc, q) => acc + prin.get(q))

  // The smallest-principal incumbent in a slot (displacement target, HP-52b).
  pure def smallest(prin: ProfId -> int, s: Set[ProfId]): ProfId =
    s.fold("", (best, x) =>
      if (best == "" or prin.get(x) < prin.get(best)) x else best)

  // Ground-truth committed depth at a slot: native aggregate + Σ active
  // profile principals. Paused legs are excluded by construction, so a paused
  // leg contributes zero depth (HP-52b).
  def trueContrib(a: Asset, t: Tier): int =
    bget(nativePool, (a, t))
      + principalSum(profPrincipal, activeOn(registered, profLegs, profPaused, a, t))

  // ================================================================
  // init
  // ================================================================
  action init: bool = all {
    registered'    = Set(),
    profLegs'      = Map(),
    profPrincipal' = Map(),
    profEscrow'    = Map(),
    profPaused'    = Map(),
    belief'        = Map(),
    nativePool'    = Map(),
    pot'           = 0,
    physIn'        = 0,
    potFunded'     = 0,
    physConsumed'  = 0,
    potDrawn'      = 0,
    cdtFilled'     = 0,
  }

  // ================================================================
  // Register a profile with elections + an initial deposit.
  // Resolves displacement per elected slot (HP-52b): a full slot displaces its
  // smallest incumbent if the newcomer outgrows it, else the newcomer's own
  // leg on that slot starts paused. DEDUPE: no two profiles share a combo.
  // ================================================================
  action RegisterProfile(p: ProfId, combo: Asset -> Tier, escrow: str, amt: int): bool = {
    val assets = combo.keys()
    // Fold over the newcomer's elected assets, resolving displacement. The
    // accumulator carries the evolving belief map, the evolving incumbent
    // pause map, and the set of the newcomer's OWN legs that must start paused.
    val reg = assets.fold(
      { bel: belief, incP: profPaused, selfP: Set() },
      (acc, a) => {
        val t = combo.get(a)
        val inc = activeOn(registered, profLegs, acc.incP, a, t)
        if (inc.size() < C)
          acc                                   // room: newcomer takes the slot
        else {
          val q = smallest(profPrincipal, inc)  // smallest incumbent
          if (amt > profPrincipal.get(q))
            // newcomer outgrows q: pause q's leg here, drop its depth
            { bel:   acc.bel.put((a, t), bget(acc.bel, (a, t)) - profPrincipal.get(q)),
              incP:  acc.incP.put(q, pausedOf(acc.incP, q).union(Set(a))),
              selfP: acc.selfP }
          else
            // newcomer cannot win the slot: its own leg starts paused
            { bel:   acc.bel,
              incP:  acc.incP,
              selfP: acc.selfP.union(Set(a)) }
        }
      })
    // Add the newcomer's principal to each of its ACTIVE (non-self-paused) legs.
    val activeSelf = assets.filter(a => not(reg.selfP.contains(a)))
    val bel2 = activeSelf.fold(reg.bel, (b, a) => {
      val t = combo.get(a)
      b.put((a, t), bget(b, (a, t)) + amt)
    })
    all {
      not(registered.contains(p)),
      amt > 0,
      escrow == "PHY" or escrow == "VIRT",
      // DEDUPE (HP-52b): reject a duplicate combo.
      registered.forall(q => profLegs.get(q) != combo),
      registered'    = registered.union(Set(p)),
      profLegs'      = profLegs.put(p, combo),
      profPrincipal' = profPrincipal.put(p, amt),
      profEscrow'    = profEscrow.put(p, escrow),
      profPaused'    = reg.incP.put(p, reg.selfP),
      belief'        = bel2,
      physIn'        = physIn + (if (escrow == "PHY") amt else 0),
      nativePool'    = nativePool,
      pot'           = pot,
      potFunded'     = potFunded,
      physConsumed'  = physConsumed,
      potDrawn'      = potDrawn,
      cdtFilled'     = cdtFilled,
    }
  }

  // Top up a profile's shared principal; patch belief on every active leg.
  action Deposit(p: ProfId, amt: int): bool = {
    val combo = profLegs.get(p)
    val activeSelf = combo.keys().filter(a => not(pausedOf(profPaused, p).contains(a)))
    val bel2 = activeSelf.fold(belief, (b, a) => {
      val t = combo.get(a)
      b.put((a, t), bget(b, (a, t)) + amt)
    })
    all {
      registered.contains(p),
      amt > 0,
      profPrincipal' = profPrincipal.put(p, profPrincipal.get(p) + amt),
      belief'        = bel2,
      physIn'        = physIn + (if (profEscrow.get(p) == "PHY") amt else 0),
      registered'    = registered,
      profLegs'      = profLegs,
      profEscrow'    = profEscrow,
      profPaused'    = profPaused,
      nativePool'    = nativePool,
      pot'           = pot,
      potFunded'     = potFunded,
      physConsumed'  = physConsumed,
      potDrawn'      = potDrawn,
      cdtFilled'     = cdtFilled,
    }
  }

  // Native single-leg bid (HP-53): physical CDT into one slot's aggregate.
  action SeedNative(a: Asset, t: Tier, amt: int): bool = all {
    ASSETS.contains(a),
    TIERS.contains(t),
    amt > 0,
    nativePool' = nativePool.put((a, t), bget(nativePool, (a, t)) + amt),
    belief'     = belief.put((a, t), bget(belief, (a, t)) + amt),
    physIn'     = physIn + amt,
    registered' = registered,
    profLegs'   = profLegs,
    profPrincipal' = profPrincipal,
    profEscrow' = profEscrow,
    profPaused' = profPaused,
    pot'        = pot,
    potFunded'  = potFunded,
    physConsumed'  = physConsumed,
    potDrawn'   = potDrawn,
    cdtFilled'  = cdtFilled,
  }

  // Fund the transmuter pot that backs virtual bids (HP-51).
  action FundPot(amt: int): bool = all {
    amt > 0,
    pot'       = pot + amt,
    potFunded' = potFunded + amt,
    registered' = registered,
    profLegs'   = profLegs,
    profPrincipal' = profPrincipal,
    profEscrow' = profEscrow,
    profPaused' = profPaused,
    belief'     = belief,
    nativePool' = nativePool,
    physIn'     = physIn,
    physConsumed'  = physConsumed,
    potDrawn'   = potDrawn,
    cdtFilled'  = cdtFilled,
  }

  // Liquidation event consuming from a NATIVE aggregate (one update, HP-53).
  action LiquidateNative(a: Asset, t: Tier, amount: int): bool = {
    val c = minI(amount, bget(nativePool, (a, t)))
    all {
      ASSETS.contains(a),
      TIERS.contains(t),
      amount > 0,
      c > 0,
      nativePool'   = nativePool.put((a, t), bget(nativePool, (a, t)) - c),
      belief'       = belief.put((a, t), bget(belief, (a, t)) - c),
      physConsumed' = physConsumed + c,
      cdtFilled'    = cdtFilled + c,
      registered' = registered,
      profLegs'   = profLegs,
      profPrincipal' = profPrincipal,
      profEscrow' = profEscrow,
      profPaused' = profPaused,
      pot'        = pot,
      potFunded'  = potFunded,
      potDrawn'   = potDrawn,
      physIn'     = physIn,
    }
  }

  // Liquidation event consuming from a PROFILE's leg. This is the cross-asset
  // core: consuming the shared principal by `c` shrinks the profile's depth on
  // EVERY active leg, so belief is patched on each (the eager HP-52 update).
  // A VIRTUAL leg is clamped to `pot x usableFraction` (HP-51 min-of), so a
  // drained pot deflates the fill and `pot` never goes negative.
  action LiquidateProfile(p: ProfId, a: Asset, amount: int): bool = {
    val combo = profLegs.get(p)
    val t = combo.get(a)
    val isVirt = profEscrow.get(p) == "VIRT"
    val cWant = minI(amount, profPrincipal.get(p))
    val potUsable = (pot * USABLE_NUM) / USABLE_DEN
    val c = if (isVirt) minI(cWant, potUsable) else cWant
    val activeSelf = combo.keys().filter(x => not(pausedOf(profPaused, p).contains(x)))
    val bel2 = activeSelf.fold(belief, (b, x) => {
      val tt = combo.get(x)
      b.put((x, tt), bget(b, (x, tt)) - c)
    })
    all {
      registered.contains(p),
      amount > 0,
      combo.keys().contains(a),
      not(pausedOf(profPaused, p).contains(a)),   // the targeted leg must be active
      c > 0,
      profPrincipal' = profPrincipal.put(p, profPrincipal.get(p) - c),
      belief'        = bel2,
      pot'           = if (isVirt) pot - c else pot,
      potDrawn'      = if (isVirt) potDrawn + c else potDrawn,
      physConsumed'  = if (isVirt) physConsumed else physConsumed + c,
      cdtFilled'     = cdtFilled + c,
      registered' = registered,
      profLegs'   = profLegs,
      profEscrow' = profEscrow,
      profPaused' = profPaused,
      nativePool' = nativePool,
      physIn'     = physIn,
      potFunded'  = potFunded,
    }
  }

  // Lazy re-entry of a paused leg from its frozen snapshot (HP-52b) when room
  // reopens on the slot. The principal was frozen intact, so its full depth
  // contribution is restored.
  action Reelect(p: ProfId, a: Asset): bool = {
    val combo = profLegs.get(p)
    val t = combo.get(a)
    val inc = activeOn(registered, profLegs, profPaused, a, t)
    all {
      registered.contains(p),
      combo.keys().contains(a),
      pausedOf(profPaused, p).contains(a),   // currently paused on a
      inc.size() < C,                        // room reopened
      profPaused' = profPaused.put(p, pausedOf(profPaused, p).filter(x => x != a)),
      belief'     = belief.put((a, t), bget(belief, (a, t)) + profPrincipal.get(p)),
      registered' = registered,
      profLegs'   = profLegs,
      profPrincipal' = profPrincipal,
      profEscrow' = profEscrow,
      nativePool' = nativePool,
      pot'        = pot,
      potFunded'  = potFunded,
      physIn'     = physIn,
      physConsumed'  = physConsumed,
      potDrawn'   = potDrawn,
      cdtFilled'  = cdtFilled,
    }
  }

  // ================================================================
  // Invariants
  // ================================================================

  // --- CDT seam (HP-50/51): never pay out more CDT than ever existed. ---
  // The headline "never overstate consumable CDT than exists", one line.
  val inv_no_overpay: bool = cdtFilled <= physIn + potFunded

  // Physical fills are backed by physical deposits (native + physical profiles).
  val inv_phys_backed: bool = physConsumed <= physIn

  // HP-51 pot clamp: a virtual fill is min-clamped to pot x usableFraction, so
  // the pot never goes negative — a drained pot deflates bids (no phantom fill).
  val inv_pot_solvent: bool = pot >= 0

  // Accounting closure: every delivered CDT is either a physical draw or a pot
  // draw, nothing created (ties the two seams together).
  val inv_conservation: bool = cdtFilled == physConsumed + potDrawn

  // --- DEPTH seam (HP-50): the queue's belief never exceeds true committed ---
  // depth at any slot. The eager cross-asset update keeps them equal; a missed
  // cross-leg patch (the modeled bug) would leave belief stale-high = overstate.
  // Understatement (belief < trueContrib) would be SAFE and is not flagged.
  val inv_never_overstate_depth: bool =
    SLOTS.forall(s => bget(belief, s) <= trueContrib(s._1, s._2))

  // Principals are non-negative (over-consumption would drive one below zero).
  val inv_principal_nonneg: bool =
    registered.forall(p => profPrincipal.get(p) >= 0)

  // HP-52b registry cap: at most C active profile legs per slot. Native
  // bidders are NOT counted here — they are registry-exempt (HP-53).
  val inv_registry_cap: bool =
    SLOTS.forall(s => activeOn(registered, profLegs, profPaused, s._1, s._2).size() <= C)

  // HP-52b dedupe: distinct registered profiles never share a combo.
  val inv_registry_dedup: bool =
    registered.forall(p => registered.forall(q => p == q or profLegs.get(p) != profLegs.get(q)))

  // HP-53: native pools are never evicted — their depth is always counted, so
  // a slot's belief is never below its native aggregate.
  val inv_native_counted: bool =
    SLOTS.forall(s => bget(belief, s) >= bget(nativePool, s))

  val safety: bool =
    inv_no_overpay
      and inv_phys_backed
      and inv_pot_solvent
      and inv_conservation
      and inv_never_overstate_depth
      and inv_principal_nonneg
      and inv_registry_cap
      and inv_registry_dedup
      and inv_native_counted

  // ================================================================
  // Randomized stepper (for `quint run --invariant=safety`)
  // ================================================================
  pure val PROFILE_IDS: Set[ProfId] = Set("p1", "p2", "p3", "p4")
  pure val ESCROWS: Set[str] = Set("PHY", "VIRT")
  pure val AMOUNTS: Set[int] = Set(10, 25, 50)
  pure val COMBOS: Set[Asset -> Tier] = Set(
    Map("BTC" -> 1),
    Map("ETH" -> 1),
    Map("BTC" -> 2, "ETH" -> 1),
    Map("BTC" -> 1, "ETH" -> 2)
  )

  action stepRegister = {
    nondet p = PROFILE_IDS.oneOf()
    nondet combo = COMBOS.oneOf()
    nondet e = ESCROWS.oneOf()
    nondet amt = AMOUNTS.oneOf()
    RegisterProfile(p, combo, e, amt)
  }
  action stepDeposit = {
    nondet p = PROFILE_IDS.oneOf()
    nondet amt = AMOUNTS.oneOf()
    Deposit(p, amt)
  }
  action stepSeedNative = {
    nondet a = ASSETS.oneOf()
    nondet t = TIERS.oneOf()
    nondet amt = AMOUNTS.oneOf()
    SeedNative(a, t, amt)
  }
  action stepFundPot = {
    nondet amt = AMOUNTS.oneOf()
    FundPot(amt)
  }
  action stepLiqNative = {
    nondet a = ASSETS.oneOf()
    nondet t = TIERS.oneOf()
    nondet amt = AMOUNTS.oneOf()
    LiquidateNative(a, t, amt)
  }
  action stepLiqProfile = {
    nondet p = PROFILE_IDS.oneOf()
    nondet a = ASSETS.oneOf()
    nondet amt = AMOUNTS.oneOf()
    LiquidateProfile(p, a, amt)
  }
  action stepReelect = {
    nondet p = PROFILE_IDS.oneOf()
    nondet a = ASSETS.oneOf()
    Reelect(p, a)
  }

  action step = any {
    stepRegister,
    stepDeposit,
    stepSeedNative,
    stepFundPot,
    stepLiqNative,
    stepLiqProfile,
    stepReelect,
  }
}
