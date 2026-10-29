# Guarded loopback helper compiler — PREPARED, NOT RUN

Driver: /private/tmp/keeper-binding-loopback-compile.py
SHA-256: b0bb2d6d67314082b95024706dfcb5bc8cd6cdd1dc8e9491e1c8694a43c5f847
Class parser/API checker: /private/tmp/keeper-binding-loopback-classcheck.py
SHA-256: dddb87c107fd3dc849f738a761414f9038e56c322ad7a58f46444587a8faf282
Pure controls: /private/tmp/test_keeper_binding_loopback_compile.py
SHA-256: 7dc2b54ab360755dd04e278c7b94576ce6d864f3d8c3d8dca97b23e6df5eb490
Frozen plan: /private/tmp/keeper-binding-loopback-compile-plan.json
SHA-256: 618704b2ccb63c9fbffdc257b8f629ca8664caac29fd549785c7aa2b8063e46c
B1 hold: /private/tmp/keeper-binding-b1-HOLD.json
SHA-256: cfc1193b2d4d432981311e3381e7f4026e1d34517b76c4e139da94cfc42815a5
Expected outcomes: /private/tmp/keeper-binding-loopback-CONTROL-EXPECTATIONS.md
SHA-256: 1cef98094c7fac5924332d084861de96e7aa45a801477ace1bf020120ed9fd34

Root pure controls command AFTER actual-source review:

    /opt/homebrew/opt/python@3.14/bin/python3.14 -B /private/tmp/test_keeper_binding_loopback_compile.py

Root guarded compile command ONLY AFTER controls and freshreview:

    /opt/homebrew/opt/python@3.14/bin/python3.14 -B /private/tmp/keeper-binding-loopback-compile.py --execute --plan-sha256 618704b2ccb63c9fbffdc257b8f629ca8664caac29fd549785c7aa2b8063e46c

Default without--execute printsPREPARED-NOT-RUN-COMPILE-ONLY. The driver can
launch ONLY the pinned javac command under inheritedguard/globalmutex;it has
no server/runtime helper invocation. One .java input emits exactly2class files,
launcher and anonymous RpcServer subclass. Actual class hashes remain absent.
The minimal child environment contains PATH/TMPDIR only;HOME is not assigned.
JVM -J-Duser.home=RUN/home and -J-Djava.io.tmpdir=RUN/tmp remain explicit;
the parent environment is unchanged.

Accepted helper-only64MiB=63MiB active sampled .java/.class/log/temp/home data
+1MiB finalreceipt reserve,INSIDE64MiB. Each receipt≤256KiB;max256files;maxclass2MiB.
Profile monitorsmax(logical bytes,allocated file/directory blocks). Observed active
cap breach aborts;final observed>64MiB is nonpositive86. It is a sampled cap,not
an instantaneous writequota. No installedJDK/jar/package copies. Compiler256MiB
heap/native overhead remains within originaltotal2GiBPGID guard;original1.5GiB
livefree,25%/15%memory,600s deadline,0.2s sampling andglobalmutex unchanged.
Foundry512MiB and B1solver256MiB profiles are not modified. B1 remains disabled.

Artifacts retained in a new0700 keeper-binding-loopback-compile-UUID run:exact
source copy,command/minimal environment,raw stdout/stderr/actual exit,validated
class metadata and classSHA256s if compilerpositive,input hashes beforeafter,
peak resources/cap observations,and groupgone/cancellationsealed finalreceipt.
The class gate provides structural/API sanity under the reviewed source and
pinned javac, with literal checks/API predicates for wildcard references,
service/main overrides,address/reflection/message limit and class identities.
It provides no argument-dataflow proof or runtime binding proof;no server runtime
assertion is made.
Unknown actual class shapes remain inconclusive;no unsupported JVM API is guessed.

Only preparation writes,primary metadata reading/hashing,and Python AST parsing
were performed by author. Pure controls,compiler,Java/server,PS/lsof and allnative
jobs remain NOT RUN. Cached RpcServer/JDK source evidence and original reviewed
Java are retained;core B1 validator unchanged0c53d7ec... and model/protocol/
properties/repo docs/Board/publicationpacket are untouched.

V1 unexecuted artifacts are preserved with .UNEXECUTED-V1 suffix. This V2
correction removes only the child HOME assignment and clarifies structural scope;
the Java source,guard,64MiB cap and all16 pure control methods are unchanged.
