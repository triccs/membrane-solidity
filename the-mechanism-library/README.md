# The Mechanism Library

A shelf for mechanisms that are **not in the live design** but are worth keeping:
ones we built and retired, ones we specified and never shipped, and ones that
carry notable evidence — a measurement, a failure, an argument — that would be
expensive to rediscover.

This is not an archive of dead code. Git already does that. This is an archive of
**reasoning**: what the mechanism was for, why it isn't in the system today, and
what would have to be true for it to come back.

## What belongs here

- A mechanism that was designed and then retired by ruling (with the ruling cited).
- A mechanism that exists as code or spec but is unwired from the live graph.
- A mechanism we rejected, where the rejection itself is the evidence.
- A mechanism from another protocol we studied closely enough to have a verdict on.

## What does not

- Live mechanisms. Those live in `docs/` and `specs/`.
- Bugs and their fixes. Those are failure archaeology, not mechanism design.
- Anything whose only content is "we didn't get to it."

## Entry format

One directory per mechanism, containing a `README.md` with:

| Section | Purpose |
| --- | --- |
| Title + subtitle | The subtitle is the **framing** — what job the mechanism does, in the words you'd use to pitch it |
| Status | Shipped / retired / never-wired / rejected, with the ruling that decided it |
| The problem it solves | Stated independently of the implementation |
| How it works | The mechanism proper, in enough detail to rebuild it |
| Evidence | Measurements, invariants, tests, audit findings — anything load-bearing |
| Why it's not live | The actual reason, not a euphemism |
| Revival conditions | What would have to change for this to come back |
| Artifacts | Where the code and spec still are |

## Index

| Mechanism | Subtitle | Status |
| --- | --- | --- |
| [Acquisition window](acquisition-window/README.md) | A pinpoint incentive program for lending TVL | Retired by ruling (HP-22, 2026-07-21); code + spec intact, unwired |
| [Fixed-rate borrowing](fixed-rate-borrowing/README.md) | Term-locked debt at a rate premium — borrow certainty as a product | Retired by ruling (2026-08-17); code deleted, in git history |
