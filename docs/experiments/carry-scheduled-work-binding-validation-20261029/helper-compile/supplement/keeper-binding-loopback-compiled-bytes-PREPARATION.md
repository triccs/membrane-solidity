# Compiled-byte wrapper controls — PREPARED, NOT RUN

This separate wrapper imports the original unchanged 16 controls (SHA
7dc2b54ab360755dd04e278c7b94576ce6d864f3d8c3d8dca97b23e6df5eb490)
and adds exactly two methods: authentic compiled Code/constant-pool parsing and
API verification; and a one-byte 127→0 initializer mutation rejected specifically
as `literal127.0.0.1 initializer differs`. The mutation exists only in memory.

Exact original class copies are read-only mode0444 in a mode0555 directory.
At wrapper load, the receipt/launch/source/input leaf pins, pre/post equality,
original class bytes, fixture hashes, class sizes and read-only modes are checked.
The inherited checker/driver/control/quarantine/core source is unchanged.

Expected suite count: 18 (6+10 original methods,2 new). This is a prospective
expectation, not an execution result. Author performed prep copying/hashing and
AST parsing only; no tests/compiler/JVM/server/PS/lsof/native jobs were run.

Root command after source review:

    /opt/homebrew/opt/python@3.14/bin/python3.14 -B /private/tmp/test_keeper_binding_loopback_compiled_bytes.py

Acceptance requires actual18 tests, no skips, no errors/failures. These checks
provide structural/API sanity under reviewed source+pinned javac; they do not
prove argument dataflow or runtime binding. Existing B1 quarantine remains closed.
