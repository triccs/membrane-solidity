# deepen-prompt (Claude Code plugin)

On each prompt you type, in any repo, Claude first writes four short answers.
It then rewrites your prompt and does the deeper version of the task, not a
bigger one:

1. What a top professional would do here that you did not ask for.
2. The rawest material to start from, instead of what is already digested.
3. The specific methods and tools.
4. What, other than you or Claude, would show the result is right.

The plugin is a skill (`skills/deepen-prompt/SKILL.md`) plus a UserPromptSubmit
hook (`hooks/deepen-prompt.py`) that reminds Claude to apply it.

## Install (once per machine, applies to every repo)

In a Claude Code terminal session:

```
/plugin install deepen-prompt --marketplace triccs/membrane-solidity
```

Answer `y` to add the marketplace (`triccs-tools`), then pick the **user**
scope. From the shell: `claude plugin install deepen-prompt --marketplace triccs/membrane-solidity`.

In the desktop app: + next to the prompt box → Plugins → Add marketplace
`triccs/membrane-solidity` → Add plugin `deepen-prompt`.

**Cloud sessions (claude.ai/code).** Each cloud container starts fresh, so a
Mac install does not reach it. Add the two lines below to the cloud
environment's setup script (environment menu in the session title bar → Edit →
Setup script). Every new cloud session then has it, in every repo:

```
claude plugin marketplace add triccs/membrane-solidity
claude plugin install deepen-prompt@triccs-tools --scope user
```

## Turn it off

- One prompt: start it with `raw:`.
- One session: set `DEEPEN_PROMPT=off` in the environment.
- Always: `claude plugin disable deepen-prompt@triccs-tools`.

Prompts that start with `/`, prompts under 4 words ("yes", "push it") and
harness messages (sub-agent reports, task notifications) never get the reminder.

## Develop

```
python3 plugins/deepen-prompt/tests/test_hook.py      # fixture test (runs in CI)
claude plugin validate --strict plugins/deepen-prompt
claude plugin validate --strict .                      # the marketplace file
```

`QA.md` records the QA pass, including the end-to-end check that the hook fires
outside any repo.
