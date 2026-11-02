import MembraneSpec.Keeper.ScheduledWorkBinding

-- Companion controls: UNVERIFIED until accepted by the pinned Lean compiler.
namespace MembraneSpec.Keeper.ScheduledWorkBinding.TerminalRecordControls

private def trust : Trust := ⟨fun _ => True, True⟩
private def native : NativeChecks := ⟨fun _ _ => True, fun _ _ _ => True⟩
private def c : Commitment := commitment (fun id => id + 100) (fun _ => 17) 9 0 5 7
private def cOther : Commitment := commitment (fun id => id + 100) (fun _ => 17) 9 1 5 7
private def committedOther : Demand := fresh cOther
private def ticket : Ticket := ⟨11, 12, 13⟩
private def receipt : Receipt := ⟨14, 15, 16⟩
private def committedDemand : Demand := fresh c
private def startedDemand : Demand := started committedDemand ticket 21
private def terminalDemand : Demand := settled startedDemand ticket receipt 22 false
private def observedDemand : Demand := settled startedDemand ticket receipt 0 true
private def emptyStore : Store := fun _ => none
private def committedStore : Store := put emptyStore 0 (some committedDemand)
private def startedStore : Store := put committedStore 0 (some startedDemand)
private def terminalStore : Store := put startedStore 0 (some terminalDemand)

theorem legal_admission : StoreStep trust native emptyStore committedStore := by
  apply StoreStep.atDemand
  exact LocalStep.admit c none committedDemand (Admission.first trivial (by decide))

theorem legal_start : StoreStep trust native committedStore startedStore := by
  apply StoreStep.atDemand
  change LocalStep trust native (some committedDemand) (some startedDemand)
  exact LocalStep.start committedDemand ticket 21 rfl trivial trivial

theorem legal_finalize : StoreStep trust native startedStore terminalStore := by
  apply StoreStep.atDemand
  change LocalStep trust native (some startedDemand) (some terminalDemand)
  exact LocalStep.finalize startedDemand ticket receipt 22 rfl rfl trivial trivial

theorem legal_observe : LocalStep trust native (some startedDemand) (some observedDemand) :=
  LocalStep.observe startedDemand ticket receipt rfl rfl trivial trivial

theorem terminal_is_terminal : Terminal terminalDemand.phase := by
  exact Or.inl rfl

theorem observed_is_terminal : Terminal observedDemand.phase := by
  exact Or.inr rfl

theorem legal_committed_started_terminal_run : Run trust native emptyStore terminalStore :=
  Run.tail (Run.tail (Run.tail (Run.refl emptyStore) legal_admission) legal_start) legal_finalize

theorem same_key_reconcile_step :
    StoreStep trust native terminalStore (put terminalStore 0 (some terminalDemand)) := by
  apply StoreStep.atDemand
  change LocalStep trust native (some terminalDemand) (some terminalDemand)
  exact LocalStep.reconcile terminalDemand terminal_is_terminal

theorem same_key_retry_step :
    StoreStep trust native terminalStore (put terminalStore 0 (some terminalDemand)) := by
  apply StoreStep.atDemand
  change LocalStep trust native (some terminalDemand) (some terminalDemand)
  exact LocalStep.admit c (some terminalDemand) terminalDemand
    (Admission.retry terminalDemand trivial (by decide) rfl)

theorem same_key_reconcile_preserved :
    put terminalStore 0 (some terminalDemand) 0 = some terminalDemand :=
  store_step_preserves_terminal_record trust native _ _ 0 terminalDemand rfl
    terminal_is_terminal same_key_reconcile_step

theorem different_key_admission_step :
    StoreStep trust native terminalStore (put terminalStore 1 (some committedOther)) := by
  apply StoreStep.atDemand
  change LocalStep trust native none (some committedOther)
  exact LocalStep.admit cOther none committedOther (Admission.first trivial (by decide))

theorem different_key_preserved :
    put terminalStore 1 (some committedOther) 0 = some terminalDemand :=
  store_step_preserves_terminal_record trust native _ _ 0 terminalDemand rfl
    terminal_is_terminal different_key_admission_step

theorem multi_key_run_preserved :
    put (put terminalStore 0 (some terminalDemand)) 1 (some committedOther) 0 =
      some terminalDemand := by
  apply run_preserves_terminal_record trust native terminalStore _ 0 terminalDemand rfl
    terminal_is_terminal
  apply Run.tail (Run.tail (Run.refl terminalStore) same_key_retry_step)
  apply StoreStep.atDemand
  change LocalStep trust native none (some committedOther)
  exact LocalStep.admit cOther none committedOther (Admission.first trivial (by decide))

-- Exercise the second terminal phase through StoreStep and Run as well.
private def observedStore : Store := put startedStore 0 (some observedDemand)

theorem observed_finalize_step : StoreStep trust native startedStore observedStore := by
  apply StoreStep.atDemand
  change LocalStep trust native (some startedDemand) (some observedDemand)
  exact legal_observe

theorem observed_terminal_reconcile_step :
    StoreStep trust native observedStore (put observedStore 0 (some observedDemand)) := by
  apply StoreStep.atDemand
  change LocalStep trust native (some observedDemand) (some observedDemand)
  exact LocalStep.reconcile observedDemand observed_is_terminal

theorem observed_terminal_step_preserved :
    put observedStore 0 (some observedDemand) 0 = some observedDemand :=
  store_step_preserves_terminal_record trust native _ _ 0 observedDemand rfl
    observed_is_terminal observed_terminal_reconcile_step

theorem observed_terminal_run_preserved :
    put observedStore 0 (some observedDemand) 0 = some observedDemand :=
  run_preserves_terminal_record trust native observedStore _ 0 observedDemand rfl
    observed_is_terminal (Run.tail (Run.refl observedStore) observed_terminal_reconcile_step)

theorem observed_terminal_retry_step :
    StoreStep trust native observedStore (put observedStore 0 (some observedDemand)) := by
  apply StoreStep.atDemand
  change LocalStep trust native (some observedDemand) (some observedDemand)
  exact LocalStep.admit c (some observedDemand) observedDemand
    (Admission.retry observedDemand trivial (by decide) rfl)

theorem observed_different_key_admission_step :
    StoreStep trust native observedStore (put observedStore 1 (some committedOther)) := by
  apply StoreStep.atDemand
  change LocalStep trust native none (some committedOther)
  exact LocalStep.admit cOther none committedOther (Admission.first trivial (by decide))

theorem observed_different_key_preserved :
    put observedStore 1 (some committedOther) 0 = some observedDemand :=
  store_step_preserves_terminal_record trust native _ _ 0 observedDemand rfl
    observed_is_terminal observed_different_key_admission_step

theorem observed_multi_key_run_preserved :
    put (put observedStore 0 (some observedDemand)) 1 (some committedOther) 0 =
      some observedDemand := by
  apply run_preserves_terminal_record trust native observedStore _ 0 observedDemand rfl
    observed_is_terminal
  apply Run.tail (Run.tail (Run.refl observedStore) observed_terminal_retry_step)
  apply StoreStep.atDemand
  change LocalStep trust native none (some committedOther)
  exact LocalStep.admit cOther none committedOther (Admission.first trivial (by decide))

-- Independent counterexample: no use of either new preservation theorem.
def UnconditionalPreservation : Prop :=
  ∀ (s successor : Store) (id : DemandId) (d : Demand),
    s id = some d → StoreStep trust native s successor → successor id = some d

theorem start_changes_record : startedDemand ≠ committedDemand := by
  intro h
  have hPhase := congrArg Demand.phase h
  change Phase.started = Phase.committed at hPhase
  cases hPhase

theorem unconditional_preservation_is_false : ¬ UnconditionalPreservation := by
  intro h
  have hSame := h committedStore startedStore 0 committedDemand rfl legal_start
  change some startedDemand = some committedDemand at hSame
  exact start_changes_record (Option.some.inj hSame)

-- The compiler negative control below is generated from this explicit legal witness.
theorem semantic_negative_witness :
    StoreStep trust native committedStore startedStore ∧
    committedStore 0 = some committedDemand ∧
    startedStore 0 ≠ some committedDemand := by
  refine ⟨legal_start, rfl, ?_⟩
  intro h
  change some startedDemand = some committedDemand at h
  exact start_changes_record (Option.some.inj h)

end MembraneSpec.Keeper.ScheduledWorkBinding.TerminalRecordControls
