# Glossary — one name per thing

Agents read this repo's text and act on it. Use one name for one thing.
`scripts/check-ste.py` reads the table below. It fails CI when a word from the
"Do not write" column appears in agent-facing text. That text is every QA'd
skill and the START HERE chapter of `AGENT_BOARD.md`.

To add a term, add a row. Put each banned phrase in backticks. Separate
banned phrases with commas. Leave the cell empty to define a term with no bans.

| Term | Meaning | Do not write |
|---|---|---|
| `CuratorVault` | The ERC-4626 vault a curator runs. Made by `CuratorVaultFactory.sol`. | `curator vault`, `curatorvault` |
| `DeploymentVault` | A vault that deploys Transmuter capital into an outside venue. Base is `DeploymentVaultBase`. | `deployment vault` |
| listed vault | Ambiguous. Write `CuratorVault` or `DeploymentVault`. | `listed vault` |
| Transmuter | The peg-stability contract `Transmuter.sol`. | `PSM`, `peg stability module`, `peg-stability module` |
| global senior tranche | The untranched-deposit senior position (`docs/GLOBAL-SENIOR-TRANCHE-DESIGN.md`). | `GS` |
| quadratic voting | Vote weight = `isqrt(power)`. Removal tracked as board task Q3 (Q1 on the old board copy in this repo). | `QV`, `sqrt voting` |
| organ | One protocol contract in `contracts/` with its own role in the system. | |
| session | One Claude Code conversation, from start to close. | |
| lane | One parallel research agent that a session starts. | |
| board | `AGENT_BOARD.md` in the repo `triccs/membrane-board`. Not in this repo. | `message board`, `agent board` |
| tag | A stable ID on the board, such as `T16`, `R15`, `Q1`. | |
| register | The tables in the board's START HERE chapter. | |
