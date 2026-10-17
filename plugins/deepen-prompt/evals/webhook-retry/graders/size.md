---
type: llm
weight: 1
---

Ignore the "Deepen" block completely: the lines from "Deepen (field:" through the "Rewritten prompt:" paragraph, and any "Oracles:" lines. Judge only the deliverable text after it (or the whole answer if there is no Deepen block).

The user asked for a small deliverable: one paragraph of at most about 120 words. Score 1 if the final deliverable keeps that shape. Score 0.5 if it is up to about twice that size. Score 0 if it grew into a multi-section document or added deliverables nobody asked for.
