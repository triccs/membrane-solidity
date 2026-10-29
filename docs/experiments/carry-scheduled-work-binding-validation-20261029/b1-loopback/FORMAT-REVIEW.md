# Retained raw measurement whitespace

The parent's full staged whitespace check exited 2 after all 52 selected paths were staged.
Its sole reported finding was `run/server.stdout:1834`, which ends with the literal text `Check the trace in: `.
The final character before the line ending is a space.

The unchanged stdout SHA256 is `f632343f9cbee1225cafad96932530b943c55a3a032a61cb8e37b8da78c41d29`.
This is raw measured process output. Removing its trailing space would alter authenticated evidence bytes.
All 44 raw source copies retain their original identities. No raw file, formatter setting or CI configuration changes.
This record documents measurement formatting, not an implementation-quality waiver.

The earlier unstaged-path check did not inspect new untracked files and cannot establish a full clean result.
The earlier raw-diff scan covered `.diff` files only and missed this stdout line.
A scoped check of all remaining staged paths is still required, excluding only this exact authenticated stdout file.
That check must be reported separately from the full staged check's exit 2.
