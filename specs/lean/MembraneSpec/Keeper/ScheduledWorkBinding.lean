import Std

/-!
LOCAL abstraction of KeeperScheduledWorkBinding, authored 2026-10-29.
STATUS: UNVERIFIED until this file is accepted by the pinned Lean compiler.

Source correspondence (symbol anchors are authoritative):
* contracts/lib/KeeperScheduledWorkBinding.sol: rootId/admit, lines 117-145:
  deterministic root; positive shares; absent admission; digest-checked retry.
* beginStart/completeStart, lines 148-196: committed -> started, evidence reads
  admitted root/shares/basis, ticket/key/epoch are retained.
* completeFinalize/_observe/reconcile, lines 223-282: started -> terminal;
  reconcile of a terminal record returns its existing evidence.
* _evidence, lines 284-313: observed kind sets executingCaller to zero.
* test/helpers/KeeperScheduledWorkExecutionHarness.sol: admit/start/finalize:
  test-only authenticated producer and atomic begin/native-call/complete wrapper.

Explicit applicability assumptions: the producer authenticates each demand and
its shares/basis (Trust.producerAuthenticated); the controller supplies atomic
orchestration (Trust.atomicController). NativeChecks represents acceptance of
the actual library's external ticket/child checks, not a proof of those checks.
These are open production integration obligations. No theorem establishes
authorization, economic-job uniqueness, production wiring, provenance of basis,
native token movement, reentrancy protection, or EVM rollback. Failed operations
are absent from this successful-transition relation; their rollback needs native
tests. In particular, there is no abort axiom or rollback theorem.

Nat abstracts identifiers, addresses and uint256 without arithmetic claims.
RootFn/DigestFn are arbitrary deterministic functions; neither is injective by
assumption. Different digests conflict unconditionally; different raw inputs
conflict only with explicit digest separation. Root uniqueness is NOT proved.
Commitment.input.demandId corresponds to the map key/hashed input; the Solidity
Demand stores the remaining fields. Pointwise Store updates abstract demands;
global active-demand/entered/flight state is intentionally omitted. Only local
completed operations are described, allowing more interleavings than Solidity.
No payment, fee, funding, reward, minReward, or RootLedger creation is modeled.
Std only; no Mathlib, sorry, axioms, or admitted proofs.
-/

namespace MembraneSpec.Keeper.ScheduledWorkBinding

abbrev DemandId := Nat
abbrev RootFn := DemandId → Nat

structure Input where
  bindingHash : Nat
  rootId : Nat
  demandId : DemandId
  shares : Nat
  principalBasis : Nat
  deriving DecidableEq

abbrev DigestFn := Input → Nat

structure Commitment where
  input : Input
  factsHash : Nat
  deriving DecidableEq

def commitment (root : RootFn) (digest : DigestFn)
    (binding id shares basis : Nat) : Commitment :=
  let input : Input := ⟨binding, root id, id, shares, basis⟩
  ⟨input, digest input⟩

inductive Phase where
  | committed | started | settledExecuted | settledObserved
  deriving DecidableEq

def Terminal (phase : Phase) : Prop :=
  phase = .settledExecuted ∨ phase = .settledObserved

inductive Kind where
  | startExecuted | finalizeExecuted | externalSettlementObserved
  deriving DecidableEq

structure Ticket where
  ticketId : Nat
  externalKey : Nat
  requestEpoch : Nat
  deriving DecidableEq

structure Receipt where
  terminalReceipt : Nat
  realizedYield : Nat
  realizedLoss : Nat
  deriving DecidableEq

structure Evidence where
  kind : Kind
  input : Input
  ticket : Ticket
  receipt : Receipt
  executingCaller : Nat
  deriving DecidableEq

structure Demand where
  admitted : Commitment
  phase : Phase
  ticket : Option Ticket
  startEvidence : Option Evidence
  terminalEvidence : Option Evidence
  deriving DecidableEq

def fresh (c : Commitment) : Demand :=
  ⟨c, .committed, none, none, none⟩

def evidence (d : Demand) (kind : Kind) (ticket : Ticket)
    (receipt : Receipt) (caller : Nat) : Evidence :=
  ⟨kind, d.admitted.input, ticket, receipt,
    if kind = .externalSettlementObserved then 0 else caller⟩

def started (d : Demand) (ticket : Ticket) (caller : Nat) : Demand :=
  { d with
    phase := .started
    ticket := some ticket
    startEvidence := some (evidence d .startExecuted ticket ⟨0, 0, 0⟩ caller) }

def settled (d : Demand) (ticket : Ticket) (receipt : Receipt)
    (caller : Nat) (observed : Bool) : Demand :=
  { d with
    phase := if observed then .settledObserved else .settledExecuted
    terminalEvidence := some (evidence d
      (if observed then .externalSettlementObserved else .finalizeExecuted)
      ticket receipt caller) }

structure Trust where
  producerAuthenticated : Input → Prop
  atomicController : Prop

structure NativeChecks where
  startAccepted : Demand → Ticket → Prop
  terminalAccepted : Demand → Ticket → Receipt → Prop

/-- Successful admissions only; hash conflict has no constructor. -/
inductive Admission (trust : Trust) (c : Commitment) : Option Demand → Demand → Prop
  | first (hAuth : trust.producerAuthenticated c.input)
      (hShares : 0 < c.input.shares) : Admission trust c none (fresh c)
  | retry (d : Demand) (hAuth : trust.producerAuthenticated c.input)
      (hShares : 0 < c.input.shares) (hHash : d.admitted.factsHash = c.factsHash) :
      Admission trust c (some d) d

/-- Relation on one demand's successfully completed local operations. -/
inductive LocalStep (trust : Trust) (native : NativeChecks) :
    Option Demand → Option Demand → Prop
  | admit (c : Commitment) (before : Option Demand) (after : Demand)
      (h : Admission trust c before after) : LocalStep trust native before (some after)
  | start (d : Demand) (t : Ticket) (caller : Nat)
      (hPhase : d.phase = .committed) (hAtomic : trust.atomicController)
      (hNative : native.startAccepted d t) :
      LocalStep trust native (some d) (some (started d t caller))
  | finalize (d : Demand) (t : Ticket) (r : Receipt) (caller : Nat)
      (hPhase : d.phase = .started) (hTicket : d.ticket = some t)
      (hAtomic : trust.atomicController) (hNative : native.terminalAccepted d t r) :
      LocalStep trust native (some d) (some (settled d t r caller false))
  | observe (d : Demand) (t : Ticket) (r : Receipt)
      (hPhase : d.phase = .started) (hTicket : d.ticket = some t)
      (hAtomic : trust.atomicController) (hNative : native.terminalAccepted d t r) :
      LocalStep trust native (some d) (some (settled d t r 0 true))
  | reconcile (d : Demand) (hTerminal : Terminal d.phase) :
      LocalStep trust native (some d) (some d)

theorem admission_existing_unchanged (trust : Trust) (c : Commitment)
    (d after : Demand) (h : Admission trust c (some d) after) : after = d := by
  cases h
  rfl

theorem exact_retry_idempotent (trust : Trust) (d : Demand)
    (hAuth : trust.producerAuthenticated d.admitted.input)
    (hShares : 0 < d.admitted.input.shares) :
    Admission trust d.admitted (some d) d :=
  .retry d hAuth hShares rfl

theorem different_hash_conflicts (trust : Trust) (c : Commitment) (d after : Demand)
    (hDifferent : d.admitted.factsHash ≠ c.factsHash) :
    ¬ Admission trust c (some d) after := by
  intro h
  cases h
  contradiction

/-- Raw inequality alone is insufficient; only this pair's digest separation is required. -/
theorem different_raw_input_conflicts (trust : Trust) (digest : DigestFn)
    (old new : Input) (d after : Demand)
    (hOld : d.admitted = ⟨old, digest old⟩)
    (hSeparation : digest old ≠ digest new) :
    ¬ Admission trust ⟨new, digest new⟩ (some d) after := by
  apply different_hash_conflicts
  rw [hOld]
  exact hSeparation

theorem admission_facts_never_overwritten (trust : Trust) (native : NativeChecks)
    (d : Demand) (after : Option Demand) (h : LocalStep trust native (some d) after) :
    ∃ successor, after = some successor ∧ successor.admitted = d.admitted := by
  cases h with
  | admit c _ _ hAdmission =>
      exact ⟨d, congrArg some
        (admission_existing_unchanged trust c d _ hAdmission), rfl⟩
  | start => exact ⟨_, rfl, rfl⟩
  | finalize => exact ⟨_, rfl, rfl⟩
  | observe => exact ⟨_, rfl, rfl⟩
  | reconcile => exact ⟨_, rfl, rfl⟩

/-- Stronger than root/shares/basis separately: all committed inputs are copied. -/
theorem successful_start_uses_admitted_inputs (d : Demand) (t : Ticket) (caller : Nat) :
    (started d t caller).startEvidence =
      some ⟨.startExecuted, d.admitted.input, t, ⟨0, 0, 0⟩, caller⟩ := by
  rfl

theorem successful_start_root_shares_basis (d : Demand) (t : Ticket) (caller : Nat) :
    ∃ e, (started d t caller).startEvidence = some e ∧
      e.input.rootId = d.admitted.input.rootId ∧
      e.input.shares = d.admitted.input.shares ∧
      e.input.principalBasis = d.admitted.input.principalBasis := by
  exact ⟨_, rfl, rfl, rfl, rfl⟩

theorem terminal_phase_cannot_reopen (trust : Trust) (native : NativeChecks)
    (d : Demand) (after : Option Demand) (hTerminal : Terminal d.phase)
    (h : LocalStep trust native (some d) after) : after = some d := by
  cases h with
  | admit c _ _ hAdmission =>
      exact congrArg some (admission_existing_unchanged trust c d _ hAdmission)
  | start => simp_all [Terminal]
  | finalize => simp_all [Terminal]
  | observe => simp_all [Terminal]
  | reconcile => rfl

theorem observed_zero_caller_and_no_finalize_claim
    (d : Demand) (t : Ticket) (r : Receipt) (caller : Nat) :
    (evidence d .externalSettlementObserved t r caller).executingCaller = 0 ∧
      (evidence d .externalSettlementObserved t r caller).kind ≠ .finalizeExecuted := by
  simp [evidence]

abbrev Store := DemandId → Option Demand

def put (s : Store) (id : DemandId) (value : Option Demand) : Store :=
  fun key => if key = id then value else s key

/-- A single successful library operation changes one demand record. -/
inductive StoreStep (trust : Trust) (native : NativeChecks) : Store → Store → Prop
  | atDemand (s : Store) (id : DemandId) (after : Option Demand)
      (h : LocalStep trust native (s id) after) :
      StoreStep trust native s (put s id after)

theorem later_different_demand_preserves_earlier_record
    (s : Store) (earlier later : DemandId) (after : Option Demand)
    (hDifferent : earlier ≠ later) :
    put s later after earlier = s earlier := by
  simp [put, hDifferent]

/-- Every field of an already terminal record survives a successful store step. -/
theorem store_step_preserves_terminal_record (trust : Trust) (native : NativeChecks)
    (s successor : Store) (id : DemandId) (d : Demand)
    (hExisting : s id = some d) (hTerminal : Terminal d.phase)
    (h : StoreStep trust native s successor) : successor id = some d := by
  cases h with
  | atDemand key after hLocal =>
      by_cases hKey : id = key
      · subst key
        rw [hExisting] at hLocal
        have hAfter := terminal_phase_cannot_reopen trust native d after hTerminal hLocal
        simp [put, hAfter]
      · rw [later_different_demand_preserves_earlier_record s id key after hKey]
        exact hExisting

/-- Repeated admissions/operations cannot overwrite admitted facts at any key. -/
theorem store_step_preserves_admission (trust : Trust) (native : NativeChecks)
    (s successor : Store) (id : DemandId) (d : Demand)
    (hExisting : s id = some d) (h : StoreStep trust native s successor) :
    ∃ nextDemand, successor id = some nextDemand ∧ nextDemand.admitted = d.admitted := by
  cases h with
  | atDemand key after hLocal =>
      by_cases hKey : id = key
      · subst key
        rw [hExisting] at hLocal
        obtain ⟨nextDemand, hAfter, hFacts⟩ :=
          admission_facts_never_overwritten trust native d after hLocal
        exact ⟨nextDemand, by simp [put, hAfter], hFacts⟩
      · exact ⟨d, by simp [put, hKey, hExisting], rfl⟩

inductive Run (trust : Trust) (native : NativeChecks) : Store → Store → Prop
  | refl (s : Store) : Run trust native s s
  | tail {s middle successor : Store} (history : Run trust native s middle)
      (step : StoreStep trust native middle successor) : Run trust native s successor

theorem run_preserves_admission (trust : Trust) (native : NativeChecks)
    (s successor : Store) (id : DemandId) (d : Demand)
    (hExisting : s id = some d) (h : Run trust native s successor) :
    ∃ nextDemand, successor id = some nextDemand ∧ nextDemand.admitted = d.admitted := by
  induction h with
  | refl => exact ⟨d, hExisting, rfl⟩
  | tail _ step ih =>
      obtain ⟨middleDemand, hMiddle, hFacts⟩ := ih
      obtain ⟨nextDemand, hNext, hNextFacts⟩ :=
        store_step_preserves_admission trust native _ _ id middleDemand hMiddle step
      exact ⟨nextDemand, hNext, hNextFacts.trans hFacts⟩

/-- Every field of an already terminal record survives any finite successful run. -/
theorem run_preserves_terminal_record (trust : Trust) (native : NativeChecks)
    (s successor : Store) (id : DemandId) (d : Demand)
    (hExisting : s id = some d) (hTerminal : Terminal d.phase)
    (h : Run trust native s successor) : successor id = some d := by
  induction h with
  | refl => exact hExisting
  | tail _ step ih =>
      exact store_step_preserves_terminal_record trust native _ _ id d ih hTerminal step

end MembraneSpec.Keeper.ScheduledWorkBinding
