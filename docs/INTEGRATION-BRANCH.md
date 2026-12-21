# The integration branch and its merge gate

**Status:** in force. **Source:** owner ruling 2026-12-16 (board Q221) and 2026-12-20 19:47 (board Q260).
**Scope:** the branch `integration` of this repo. It does not change `master`. Only the owner moves `master`.

## Why this exists

On 2026-12-20 thirty-two pull requests were open. Most were stacked on each other. None could merge, because no branch had a rule for merging and the suite was red on every base.
This page is that rule. `audit/integration/known-red.json` is the list of what is already red.

## The branch

- `integration` started at `fix/q102-batch5` @ `d21d7847`, the tip of the canonical stack (pull requests 41 to 46).
- That start is **checkpoint 0**. It was not gated. Its red tests are the baseline.
- New work branches from `integration` and targets `integration`.

## The gate

A change merges into `integration` only when all four hold.

1. **No worse than the baseline.** The CI run of the pull request adds no red.
   `python3 scripts/check-known-red.py --run <run id>` must exit 0.
   It fails on a new failing test, on a chunk with more failures than the baseline, and on a job that is green on the baseline and red now.
2. **A second agent tried to break it.** An agent that did not write the change reads it with the aim to refute it. Its record goes on the agent board under the tag of the change.
   The record names what was tried and what was found. "Looks fine" is not a record.
3. **The change has a source.** It implements a ruling of the owner rulings register, or it fixes a registered defect. The pull request names the ruling or the defect.
4. **The writer does not merge.** The session that wrote the change never merges it. The reviewer of step 2 may merge.

A change that touches a skill also passes the skill QA gate. A change that touches a contract also follows `.claude/skills/membrane-change-control`.

## The merge commit

Merge with a merge commit, not a squash, so the reviewed commits stay. The message carries these trailers.

```
Written-By-Model: <model that wrote the code>
Written-By-Session: <session link>
Reviewed-By-Model: <model that tried to break it>
Reviewed-By-Session: <session link>
Review-Record: <board tag of the review record>
Known-Red-Check: run <run id>, exit 0
```

A separate model reviews the whole branch again before launch. The trailers tell it who wrote and who reviewed each change.

## The baseline

- `audit/integration/known-red.json` holds the red tests of checkpoint 0 by CI chunk, and the state of each CI job.
- `audit/integration/KNOWN-RED.md` sorts them by cause.
- **The baseline only shrinks between checkpoints.** A change that fixes a red test says so. The list is rewritten at a checkpoint, never to let a new red in.
- To rewrite it: `python3 scripts/check-known-red.py --write --run <run id of the integration tip>`.
- **Fuzz tests are not seeded, so a run can find a failure that the base also has.** Such a failure blocks the merge until someone replays its counterexample on the base commit.
  - If it fails on the base too, add it to `fuzz_found` in `known-red.json` with the counterexample, and open a board entry for the defect.
  - If it passes on the base, the change caused it. Fix the change.
  - A `fuzz_found` test is known but not counted. It leaves the list when its defect is fixed.
- The checker refuses a run whose test chunks are not finished (exit 2). A run read too early looks better than it is.

## Checkpoints

- A checkpoint is taken after each fix batch and after each newly built mechanism.
- At a checkpoint the baseline is rewritten from the CI run of the `integration` tip, and the board gets an entry with the commit and the counts.
- The owner moves `master` to a checkpoint when he chooses to.

## What the gate cannot see

- CI kills the two full-build jobs (`build / size gate`, `cold monolithic build gate`) before they finish. Coverage fails on a stack-depth error. So contract size and coverage are **not** checked by this gate today.
- `scripts/check-known-red.py` names tests by function name inside a chunk. Two suites with the same test name in one chunk are told apart only by count.
- A cloud agent session cannot compile the whole repo. It runs single test files. The CI run is the evidence for step 1.
