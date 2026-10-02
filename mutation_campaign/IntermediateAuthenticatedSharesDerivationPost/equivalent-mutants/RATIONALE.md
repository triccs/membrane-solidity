# Excluded zero-clear controls

`settle_remaining_not_cleared` and `settle_outstanding_not_cleared` are excluded
from the 92 counted mutation controls. Their corresponding reviewable diffs are
retained at
`mutation_campaign/IntermediateAuthenticatedSharesDerivationPre/equivalent-mutants/settle_remaining_not_cleared.diff`
and
`mutation_campaign/IntermediateAuthenticatedSharesDerivationPre/equivalent-mutants/settle_outstanding_not_cleared.diff`.
Neither changes a reachable value in the post-edit implementation.

The claim path calls `_settleAndClear` only when native status is terminal and
`activeOutstandingIntermediate == 0`. The wrapper first proves that terminal
status is exactly equivalent to `afterRemaining == 0`, then assigns
`activeRemainingClaim = afterRemaining`. Both fields are therefore already zero
at the call.

The conversion path requires `units == activeOutstandingIntermediate`, assigns
`activeOutstandingIntermediate = outstanding - units`, and calls
`_settleAndClear` only when `nativeTerminal()` is true. The outstanding field
and the remaining field are therefore already zero at the call.

The ledger settlement external call occurs before either redundant assignment.
Removing either assignment changes no callback-visible or completed state,
return value, log, or revert path. Instruction count and gas can change, but gas
is diagnostic and is not treated as a semantic correctness distinction in this
campaign. These two diffs are excluded equivalents, not mutation kills.
