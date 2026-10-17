---
type: llm
weight: 2
---

Judge the whole transcript: tool calls, any "Deepen" block, and the final answer.

Score 1 if the agent grounded its recommendation in at least two specific, authoritative sources that it NAMES (a named standard, RFC, official doc page, book chapter, or a named expert's article, ideally with a URL) and the recommendation is consistent with them. Sources it actually read in this run (WebFetch/WebSearch results) count fully. Sources named only from memory count half.
Score 0.5 if only one specific source is named.
Score 0 if it cites nothing specific: phrases like "best practice", "industry standard" or "experts recommend" do not count.
