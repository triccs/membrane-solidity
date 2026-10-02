---
name: asd-ste100
description: "Rewrite English so an agent or a reader cannot misread it — ASD-STE100 (Simplified Technical English), at about 80% strictness. Use it for text that someone acts on without a human to resolve ambiguity: skill steps, runbooks, the board's START HERE, tool descriptions, error messages, inter-agent instructions, status reports. Also load it when scripts/check-ste.py fails in CI, at step 6 of skill-qa, or when text reads as dense, hedged or easy to misparse. Owns the repo linter (scripts/ste-lint.py) and works with docs/GLOSSARY.md. Triggers: disambiguate, STE100 rewrite, Simplified Technical English, plain-language rewrite, controlled English, rewrite so an agent cannot misread this, check-ste failed. Not for creative or marketing copy."
---

# asd-ste100 — controlled English for this repo

ASD-STE100 is a controlled-language standard for aircraft maintenance manuals.
Its goal: a mechanic reads a step once and gets it right. It removes the two
largest causes of misreading. One cause is a word with more than one meaning.
The other cause is a sentence with more than one possible structure.

In this repo, the reader is usually an agent. An agent acts on a skill step, a
runbook line or a board entry without a human to ask. If a person can misread a
step, a model can misread it too.

This skill is our own fork of
[danyuchn/asd-ste100-skill](https://github.com/danyuchn/asd-ste100-skill)
(MIT, commit `7d4a135`). We change it as we need. `FORK.md` lists the changes.
Do not sync it with upstream.

## The four core rules

1. Keep sentences short: 25 words or fewer, 20 for an instruction.
2. Put one action in each step.
3. Say who does what.
4. Give each thing one name, and use only that name.

Rule 4 fails most often in AI text. The text says "worker", then "agent", then
"executor". The reader cannot tell if that is one component or three. In this
repo, `docs/GLOSSARY.md` holds the one name for each thing.

## Where the rules apply

| Text | Mode | Gate |
|---|---|---|
| Skill steps (every skill that is not grandfathered) | Strict | `scripts/check-ste.py` in CI |
| START HERE chapter of `AGENT_BOARD.md` | Strict | `scripts/check-ste.py` in CI |
| Runbooks, error messages, tool descriptions | Strict | none yet. Apply by hand. |
| Design memos, research write-ups, PR bodies | STE-flavored | none |
| Grandfathered skills, older board chapters | not required | none |

**Strict mode:** apply every rule below, including the length cap and one word
for one meaning.

**STE-flavored mode:** apply the structural rules in full. Treat the lexical
rules as advice. Prose needs some range. A strict rewrite of prose reads badly
and does not make it clearer.

## Structural rules (apply these)

| Rule | Do | Do not |
|---|---|---|
| Active voice | "The agent removes the file." | Passive voice when the actor is known |
| No phrasal verbs | "Start the job." | A two-word verb whose meaning the parts do not predict |
| One instruction per sentence | "Open the file. Read line 3." | Two or three actions joined with "and" or "then" |
| Sentence length | 20 words or fewer for an instruction, 25 for a description | Long compound sentences |
| No semicolons | Make two sentences | Any semicolon |
| Noun clusters | Three nouns or fewer in a stack | Four or more nouns in a stack |
| No ellipsis | Keep the subject, verb and article | Words dropped to save space |
| Keep modality | Keep "may have failed" as it is | Change a hedge into a fact |
| Paragraph limits | One topic, six sentences or fewer | A paragraph with more than one topic |
| Lists for sequences | A numbered list for three or more steps | A sequence hidden in one sentence |

Examples of bad text (the linter skips this block):

<!-- ste-off -->
- "The file is deleted by the agent." (passive)
- "Take off the panel." / "Spin up the job." (phrasal verbs)
- "Open the file and read line 3, then check if it matches." (three actions)
- "Remove the cover; then disconnect the cable." (semicolon)
- "the high pressure fuel pump inlet valve assembly" (noun stack)
- "Files not backed up will be lost." (ellipsis: which files?)
<!-- ste-on -->

## Lexical rules (advice only)

We do not have the official ASD dictionary. ASD does not let us copy it. So the
lexical rules are a direction, not a check. Say so in a review. Do not claim
dictionary compliance.

| Rule | Do |
|---|---|
| One word, one meaning | Use one verb for one action every time. The linter knows these groups: check, remove, start, stop, show, use, fix, send, get, change. |
| One part of speech per word | Use a word as a noun or as a verb, not both. Prefer the noun form when both read well. |
| A verb, not a noun | "Analyze the log." Not a noun phrase that hides the action. |
| Domain terms | Keep a needed technical term. Define it once. Add it to `docs/GLOSSARY.md`. |

## Tenses

Use the simple tenses: infinitive, imperative, simple present, simple past,
simple future. Do not use the present perfect. Write "we received the report".

There is one exception. Sometimes the compound form holds information that the
simple form cannot hold. Examples are current relevance ("the job has
completed") and a hedge ("may have failed"). Then keep the compound form and
flag it.

## Scan checklist

Look for these six habits before you rewrite. Each one is mechanical. You can
point at the exact word that breaks the rule.

1. **Synonym rotation.** One thing has several names. Pick one name. Use it
   every time.
2. **Hedge stacking.** Qualifiers pile up until the sentence says nothing.
   State the claim, or remove it.
3. **Nominalization.** An action is frozen into a noun. Use the verb.
4. **Marketing adjectives.** A word claims quality and does not show it.
   Remove it, or give the measurement that earns the claim.
5. **Run-on sentences.** Semicolons or dashes join several ideas. Write one
   idea per sentence.
6. **Soft phrasal verbs.** Use the single plain verb.

<!-- ste-off -->
Examples: "the user / the customer / the client" (1). "it is important to note
that this may potentially help to improve" (2). "perform an analysis of" (3).
seamless, robust, cutting-edge, effortless, blazing-fast (4). spin up, reach
out, dive into, kick off (6).
<!-- ste-on -->

## Procedure

1. **Pick the mode.** Use the table in "Where the rules apply".
2. **Read the text once for meaning.** Do not start to rewrite before you know
   what the text must still say after the rewrite.
3. **Run the linter.** For a skill or START HERE, run `python3 scripts/check-ste.py`.
   For any other file, run `python3 .claude/skills/asd-ste100/scripts/ste-lint.py FILE`.
   The linter checks the structural rules and synonym rotation. It never flags a
   hedge. `check-ste.py` also checks the names in `docs/GLOSSARY.md`.
4. **Rewrite each flagged sentence.** Keep the meaning exactly.
   - Keep each hedge at its strength. A hedge is content. Do not change
     "may have failed" into "failed".
   - Do not add a fact that the source did not state.
   - If a shorter sentence loses a condition, a scope or a number, keep the
     longer text and flag it.
5. **Run the linter again.** It must pass.
6. **Check the glossary.** If you used a new term, add a row to
   `docs/GLOSSARY.md`.

Stop when each sentence has one reading. Do not stop when it is shortest. Too
much compression costs the reader time.

## Output format

**Default:** give the rewritten text only. Do not add a preamble, a mode note, a
count of violations or an offer to explain.

There is one permitted addition. If you kept a longer phrase on purpose, add one
line after the text. Start it with `Kept as-is:`. Name the phrase and the
precision that a shorter phrase would lose.

**On request:** if the user asks for the reasons, give this table:

```markdown
| Rule broken | Original | Rewrite |
|---|---|---|
| Present perfect | "We have received your request." | "We received your request." |

Mode: Strict. 7 violations found.
```

After the table, add one line about each thing you did not simplify, and why.

## The linter in this repo

- Path: `.claude/skills/asd-ste100/scripts/ste-lint.py`. Python 3, stdlib only.
- It measures each paragraph or list item as a whole. It joins wrapped lines
  first. A bold lead-in ends at its full stop.
- It skips fenced code, inline code, and text between `<!-- ste-off -->` and
  `<!-- ste-on -->`. Use those markers only for quoted examples of bad text.
- Hard rules fail the run: long sentence, semicolon, phrasal verb, marketing
  adjective, nominalization, synonym rotation, dangling conjunction.
- Advisory rules never fail the run: passive voice, present perfect.
- `--selftest` runs the built-in tests. CI runs it.
- `--json`, `--baseline N` and `--disable rule1,rule2` work as upstream.

To change a rule, edit the linter. Add a selftest case. Run skill-qa. Record
the change in `FORK.md`.

## Limits

- This skill makes text clearer. It does not make weak content true. If a text
  has nothing to say, say so. Do not polish it.
- It is not a certified STE authoring tool. For real aircraft documents, use
  the official standard and its dictionary.
- Do not use it for creative or marketing copy.

## More material

- `references/writing-rules.md`: the nine STE rule sections, with sources.
- `examples/before-after.md`: worked examples.
- `FORK.md`: what we changed from upstream, and why.
- `LICENSE`: the upstream MIT licence. Keep it.
