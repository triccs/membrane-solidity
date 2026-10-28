# Frozen candidate AST → LCOV structural reconciliation

Scratch-only preparation, 2026-10-28. No compiler, Forge, Slither, installed-source writes, protocol changes or new contract tests. Coverage gate remains OPEN. Research-methodology and verification workflow applied: observable finish condition is exact reproducibility from the authenticated e040dc3d packet, with mutation controls rejecting changed AST/source and malformed records.

```text
published e040 bytes → ordinary42 AST + same candidate source
                    → instrumented LCOV + coverage65 receipt
                    → structural map / unresolved counter observations
```

`verify_mapping.py --write` created the frozen evidence extracts and `AST_LCOV_MAPPING.json`; default verification reconstructs the result from the pinned published archive and compares every saved extract. `--packet` can point at a relocated copy of that same authenticated packet. It requires its existing evidence manifest and archive; it imports no installed framework.

Mapping records carry AST node ID, UTF-8 byte span, file ID, start/end lines, source hash and exact span hash. The 55 concrete declarations are 53 functions and two modifiers, each with declared signature, visibility, body span, optional selector, and matching raw FN name inside the authentic declaration span. The separate interface declaration is excluded. FNDA counts remain raw/unvalidated; FN lacks overload signatures and this source's unique declarations resolve identity only here.

Every IfStatement(82), Conditional(13), LogicalBinary(29), ForStatement(3), WhileStatement(5), Return(48) is listed with emitted start-line and within-span records. No start-line record is labelled missing when it is present. All line-only mappings are explicitly ambiguous: nested nodes share lines/spans and LCOV does not encode AST node/edge identity. The exact82 if-start line set equals the82 emitted branch-location set; this does not validate ternary/short-circuit/loop obligations or branch-arm truth assignments. This is not a policy defining a new executable denominator.

The exact11 zero DA lines and10 unhit BRDA identities are retained separately. Concrete observations preserve binary-search zero returns despite success assertions, reset-call zero counters followed by hit returns, first-checkpoint dispatch0 followed by535 pushes, and decreasing-body737 hits with an unhit branch record. These are counter inconsistencies/attribution questions, not accepted waivers, unreachability proofs or proof of a particular compiler/producer cause. Frozen test assertions include firstRawObservationAfter success and NotVault rejection; source plus selected-success receipt does not reconstruct a new runtime trace.

The AST is from the ordinary42 compiler output, while LCOV is from a coverage-instrumented compilation. Source bytes match the frozen candidate49d exactly; we do not claim the ordinary AST is the instrumented AST. Full source-span/edge attribution still requires producer instrumentation evidence. No gate closes and no extra test is proposed merely to turn a broken probe green.

Commands (Python only):

```sh
python3 verify_mapping.py
python3 test_mapping_controls.py
```

The seven controls cover actual reconstruction, duplicate DA/BRDA/FNDA records, inconsistent totals, changed source and changed AST. Parent and fresh review must inspect the mapping/verifier before accepting its structural findings. Shared Board is intentionally untouched under task ownership; no publication or commit performed.
