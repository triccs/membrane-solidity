# Carry maturity: selected preprocessor input identity

The parent independently reconstructed the original invariant-test compiler input
and matched its Ethereum Keccak-256 against the saved Test, Handler and helper49
metadata. [PARENT_RESULT.json](PARENT_RESULT.json) and
[processed-invariant-test.sol](processed-invariant-test.sol) are byte-exact records
of that specific parent check; [PARENT_CHECK_MANIFEST.json](PARENT_CHECK_MANIFEST.json)
pins their origin and bytes. They are **not** results from the new verifier below.
The parent executed the corrected verifier: the positive check passed and both
selected negative controls failed at their intended checks, as recorded in
[corrected-parent/PARENT_TESTS.json](corrected-parent/PARENT_TESTS.json). The first verifier
execution failed before accepting any artifact because it required whole-object
equality between typed metadata and raw metadata; that historical failure is
preserved in [metadata-diagnosis](metadata-diagnosis/MANIFEST.json).

The reconstruction changes the sole `new CuratorCarryLedger()` expression to the
typed `VmContractHelper49(...).deployCode({_artifact: ...})` expression, then appends
the exact helper raw-string template extracted from pinned `deps.rs`, with empty
helper imports. The 49 parameter was observed in the HIR-derived output; this
package does not recompute Solar's numbering. The resulting 19,262-byte input has
SHA-256 `489574f6a20ab649a59689d36357bb0448b5d2898a1afb42c9b2bc245656d775`
and Ethereum Keccak-256
`7a9ef9666dfb3373fee85e4948214367460ed692c88a4113552cb38138a99299`.

```text
raw b902… test + sole constructor replacement + extracted helper template
    → processed input 489574… / Keccak 7a9ef9…
    → selected saved metadata matches
runtime artifact resolution / executed ledger bytes / all 49 dependencies
    → still unproven
```

## Replay

Requires Python and `Crypto.Hash.keccak` (PyCryptodome); no SHA3 substitute or
installation step is supplied. Requires the local pinned primary Rust files and
original project plus selected saved artifacts. The script never invokes a
compiler, Forge, Node, network or EVM. It extracts a literal template, rather than
porting the upstream Rust transformation algorithm. Output must be a new directory
whose parent exists; neither `processed.sol` nor `result.json` is overwritten.

```sh
python3 docs/experiments/carry-maturity-preprocessor-identity/verify_identity.py \
  --primary-dir /private/tmp/carry-foundry-preprocessor-pinned-20261016 \
  --project /private/tmp/carry-maturity-focused-validation/original \
  --output-dir /private/tmp/carry-maturity-preprocessor-verifier-parent-result
```

The verifier checks the raw test/ledger pins and all three primary-source Git blob
SHA-1 and SHA-256 pins; computes exact input/output identities; checks Test and
Handler processed-source metadata and standalone Ledger source metadata; and
records selected artifact file, creation bytecode, runtime bytecode and metadata
source hashes. It requires both metadata representations and reconciles only absent empty
function-output arrays, omitted root NatSpec string fields (`title`, `details`,
`notice` in userdoc/devdoc), and the empty-context leading `:` in remappings.
Every normalization records its JSON path and typed before/after and raw values.
After those precise transformations, the full objects must be equal, including
sources, compiler and every other setting. Unexpected differences still fail.
The independent [parent diagnosis](metadata-diagnosis/PARENT_RESULT.json) found
14 such differences in Test, 11 in Handler and 12 in Ledger.

After the expected source hashes pass, each selected saved runtime artifact must
bind to its exact raw metadata through its CBOR IPFS digest. This check accepts
only the observed 53-byte solc 0.8.28 trailer and raw metadata smaller than 262,144
bytes, encoded as a single UnixFS File in a Data-only DAG-PB node. It is not a
general-purpose IPFS parser. The parent independently confirmed those three
bindings before this correction; the corrected verifier subsequently reproduced those bindings in the positive
parent run. A NatSpec-only raw-metadata edit may normalize structurally, but must
still fail the unchanged runtime CID binding. A matching bad source hash in
both representations must fail the expected source-hash check first.
It records all input identities again after verification. A failure records its
reason and exits nonzero; a result is limited to selected input identity.

Static PUSH-instruction decoding corroborates the optimized selector
`04d4192d << 229`, equivalent to `deployCode(string)` selector `9a8325a0` in the
high four bytes, alongside both words of the exact 58-byte artifact identifier
`contracts/vaults/CuratorCarryLedger.sol:CuratorCarryLedger`. It skips Solidity's
CBOR trailer. This examines saved artifact runtime bytecode constants; it does not
infer an executed call from the helper interface's `getCode` declaration, prove
control-flow reachability, authenticate deployed code, or establish the runtime
resolver's artifact choice.

Native validation, candidate invariant completion and broader gates remain
pending. This selected-input match does not reauthenticate the earlier 49-pass
run, prove all 49 dependencies, establish a gas comparison, or adopt the candidate.
The historical 62-payload evidence bundle is unchanged.

## Parent execution and negative controls

[The parent test record](corrected-parent/PARENT_TESTS.json) pins verifier SHA-256
`8b5e101313e1b61313cebc7093464d30cc6a4caa212ff7c6bb57a71ea1b08b8a`.
[The copy manifest](corrected-parent/MANIFEST.json) records origins and hashes for
all four JSON records. No full negative project or artifact is vendored here.

| Parent check | Observed result |
|---|---|
| [Positive](corrected-parent/positive/result.json) | Exit 0; exact 19,262-byte processed input; all checked inputs unchanged; 14 Test, 11 Handler and 12 Ledger normalizations; all three selected runtime metadata bindings match |
| [Matching bad source](corrected-parent/bad-source/result.json) | Exit 1 at `CarryFullCloseMaturityInvariantTest: processed test metadata mismatch`, before runtime metadata binding |
| [Raw NatSpec change](corrected-parent/bad-raw-documentation/result.json) | Exit 1 at `rawMetadata does not bind to saved runtime CBOR/IPFS digest` |

The bad-source recipe uses a scratch copy of the selected Test artifact, sets
`metadata.sources["test/CarryFullCloseMaturityInvariant.t.sol"].keccak256` to
`0x` followed by 64 zeroes, then serializes that modified typed object as
`rawMetadata`. The representations deliberately agree on the wrong source hash;
the saved bytecode remains unchanged. Run the verifier with that copied project
and a new output directory. This negative targets the expected source check,
not representation equality or the later metadata binding.

The independent raw-documentation recipe starts from the original artifact and
appends ` [negative control: changed raw documentation]` to
`json.loads(rawMetadata).output.userdoc.notice`, serializing it back while leaving
typed metadata, source hashes and saved runtime bytecode unchanged. Its permitted
NatSpec normalization still occurs, then the changed raw metadata fails its
unchanged runtime CID binding. Run against a separate project/output directory.
The author did not run either control; these records are the parent's executions.
No compiler, Node or EVM execution occurred in these verifier checks.

## Primary source provenance and licensing

[PRIMARY_SOURCES.json](PRIMARY_SOURCES.json) records the three exact GitHub paths,
commit, URLs and independently checked Git blob/SHA-256 identities. The files were
retrieved through the GitHub connector at commit
`b0a9dd9ceda36f63e2326ce530c10e6916f4b8a2`:

- [deps.rs](https://github.com/foundry-rs/foundry/blob/b0a9dd9ceda36f63e2326ce530c10e6916f4b8a2/crates/common/src/preprocessor/deps.rs)
- [mod.rs](https://github.com/foundry-rs/foundry/blob/b0a9dd9ceda36f63e2326ce530c10e6916f4b8a2/crates/common/src/preprocessor/mod.rs)
- [data.rs](https://github.com/foundry-rs/foundry/blob/b0a9dd9ceda36f63e2326ce530c10e6916f4b8a2/crates/common/src/preprocessor/data.rs)

No full upstream Rust files or API response contents are vendored here. Consult
[the upstream tree at that commit](https://github.com/foundry-rs/foundry/tree/b0a9dd9ceda36f63e2326ce530c10e6916f4b8a2)
for upstream licensing; this package makes no new licensing claim. The connector
returned decoded UTF-8 strings. Re-encoding without newline normalization matched
the expected Git blob IDs; HTTP wire serialization and headers were unavailable.
