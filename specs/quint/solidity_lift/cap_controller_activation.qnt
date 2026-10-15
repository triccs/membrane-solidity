// PORT-ONLY model of CapController's first-activation latch.
// No Rust counterpart: the Solidity controller's activation bit and event are
// an implementation surface added for the Solidity carry integration.
module cap_controller_activation {
  pure val MIN_EXTERNAL_THRESHOLD: int = 10

  var isActivated: bool
  var activationEvents: int
  var currentCap: int
  // Ghost history records the first gate-satisfying activation and whether
  // the latch has ever been set; neither is a Solidity storage field.
  var activationGateWitness: bool
  var everActivated: bool

  // These are the inputs to the first-activation decision, not stored fields.
  action init: bool = all {
    isActivated' = false,
    activationEvents' = 0,
    currentCap' = 0,
    activationGateWitness' = false,
    everActivated' = false,
  }

  // One call represents an observation update and control-law evaluation.
  // `fullBaseline` abstracts exactly the full 4,320-observation window;
  // `baselineRatio` uses a small integer scale for the 10% threshold.
  action Evaluate(ageMature: bool, fullBaseline: bool, baselineRatio: int): bool = all {
    baselineRatio >= 0,
    activationGateWitness' = if (activationGateWitness) true else
      (not(isActivated) and ageMature and fullBaseline and baselineRatio >= MIN_EXTERNAL_THRESHOLD),
    everActivated' = if (everActivated) true else
      (ageMature and fullBaseline and baselineRatio >= MIN_EXTERNAL_THRESHOLD),
    isActivated' = if (isActivated) true else
      if (ageMature and fullBaseline and baselineRatio >= MIN_EXTERNAL_THRESHOLD) true else false,
    activationEvents' = if (isActivated) activationEvents else
      if (ageMature and fullBaseline and baselineRatio >= MIN_EXTERNAL_THRESHOLD) activationEvents + 1 else activationEvents,
    currentCap' = currentCap,
  }

  // The control law may ratchet the output independently after activation.
  action RatchetCap(nextCap: int): bool = all {
    nextCap >= currentCap,
    currentCap' = nextCap,
    isActivated' = isActivated,
    activationEvents' = activationEvents,
    activationGateWitness' = activationGateWitness,
    everActivated' = everActivated,
  }

  val inv_activation_latched = activationEvents <= 1 and
    isActivated == (activationEvents == 1) and
    isActivated == activationGateWitness and
    isActivated == everActivated

  action step = any {
    Evaluate(true, true, 9),
    Evaluate(true, true, 10),
    Evaluate(true, true, 11),
    Evaluate(false, true, 10),
    Evaluate(true, false, 10),
    Evaluate(false, false, 9),
    RatchetCap(currentCap + 1),
  }
}
