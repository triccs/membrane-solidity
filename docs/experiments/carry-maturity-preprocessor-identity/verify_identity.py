#!/usr/bin/env python3
"""Replay one observed preprocessor input and compare selected artifact metadata.

Does not compile, execute EVM bytecode, resolve artifacts, or establish all-source identity.
Requires pycryptodome's Ethereum Keccak implementation; no SHA3 fallback.
"""
import argparse
import hashlib
import json
from pathlib import Path
import re
import sys

from Crypto.Hash import keccak

COMMIT = 'b0a9dd9ceda36f63e2326ce530c10e6916f4b8a2'
PRIMARY = {
    'deps.rs': ('25228aba18c829842607c483084559816a8c30b9', '75d75a68e9dc79af07243b22a767a796cfcf207cc5d476728f0ee1c65e5f4ab4'),
    'mod.rs': ('bc27cca580eee0067cd5f069d2d8a1250be2b9c7', '8774b63e0f9f82a15e577c2fec89a77871c9214644a63191ec7d8389ba831ed2'),
    'data.rs': ('d76c025a9f63aa89a67decf0b16f9d803fda445a', 'bfbb72de9ed405f9c0e7501b01bfe453717dc64acb84d3235683d092e1482a4f'),
}
TEST = 'test/CarryFullCloseMaturityInvariant.t.sol'
LEDGER = 'contracts/vaults/CuratorCarryLedger.sol'
ARTIFACT = LEDGER + ':CuratorCarryLedger'
RAW_TEST_SHA = 'b9026b2ec8f30ae13670a9658a3c2a30609c5588e807ee920a94b4ce2415ca46'
LEDGER_SHA = 'fec1a31a6931c482f8c92aca32c366a65790624b949a8c1a4ce581c232b7cba8'
LEDGER_KECCAK = '71575aef717d520193ecd8e304cd168db47049aed5ae285935f02ce571e90366'
PROCESSED_SHA = '489574f6a20ab649a59689d36357bb0448b5d2898a1afb42c9b2bc245656d775'
PROCESSED_KECCAK = '7a9ef9666dfb3373fee85e4948214367460ed692c88a4113552cb38138a99299'


def require(condition, message):
    if not condition:
        raise ValueError(message)


def identity(raw):
    return {'bytes': len(raw), 'sha256': hashlib.sha256(raw).hexdigest(),
            'keccak256': keccak.new(digest_bits=256, data=raw).hexdigest()}


def read_input(path, report):
    raw = path.read_bytes()
    report['inputs'][str(path.resolve())] = identity(raw)
    return raw


def pushes(raw):
    """Decode instruction boundaries, skipping PUSH payloads; no CFG/reachability claim."""
    # Solidity appends a CBOR metadata map and a two-byte big-endian length.
    # Those bytes are data, not executable PUSH instructions.
    trailer_size = int.from_bytes(raw[-2:], 'big') if len(raw) >= 2 else 0
    if trailer_size and trailer_size + 2 <= len(raw) and 0xa0 <= raw[-trailer_size-2] <= 0xbf:
        raw = raw[:-trailer_size-2]
    result = []
    pc = 0
    while pc < len(raw):
        size = raw[pc] - 0x5f if 0x60 <= raw[pc] <= 0x7f else 0
        require(pc + 1 + size <= len(raw), 'truncated PUSH at ' + str(pc))
        if size:
            result.append({'pc': pc, 'size': size, 'hex': raw[pc+1:pc+1+size].hex(),
                           'following_hex': raw[pc+1+size:pc+1+size+3].hex()})
        pc += 1 + size
    return result


def metadata(artifact):
    """Reconcile only the three observed typed-serialization differences."""
    typed = artifact['metadata']
    typed = json.loads(typed) if isinstance(typed, str) else typed
    normalized = json.loads(json.dumps(typed))
    raw = json.loads(artifact['rawMetadata'])
    changes = []

    def insert_missing(target, key, value, path):
        target[key] = value
        changes.append({'path': path, 'typed_before': {'present': False},
                        'typed_after': {'present': True, 'value': value}, 'raw_value': value})

    # Only absent empty function-output arrays; nonempty or changed outputs fail equality.
    typed_abi = normalized['output']['abi']
    raw_abi = raw['output']['abi']
    require(len(typed_abi) == len(raw_abi), 'metadata ABI lengths disagree')
    for index, (left, right) in enumerate(zip(typed_abi, raw_abi)):
        if ('outputs' not in left and right.get('outputs') == []
                and left.get('type') == right.get('type') == 'function'):
            insert_missing(left, 'outputs', [], '$.output.abi[' + str(index) + '].outputs')

    # Only root NatSpec strings omitted by typed userdoc/devdoc serialization.
    for category in ('userdoc', 'devdoc'):
        left = normalized['output'][category]
        right = raw['output'][category]
        for key in ('title', 'details', 'notice'):
            if key not in left and key in right and isinstance(right[key], str):
                insert_missing(left, key, right[key], '$.output.' + category + '.' + key)

    # A leading ':' denotes an empty remapping context. Nothing else is stripped.
    left = normalized['settings']['remappings']
    right = raw['settings']['remappings']
    require(len(left) == len(right), 'metadata remapping counts disagree')
    for index, (typed_value, raw_value) in enumerate(zip(left, right)):
        if (isinstance(typed_value, str) and isinstance(raw_value, str)
                and raw_value.startswith(':') and raw_value[1:] == typed_value
                and not typed_value.startswith(':') and '=' in typed_value
                and ':' not in typed_value.split('=', 1)[0]):
            left[index] = raw_value
            changes.append({'path': '$.settings.remappings[' + str(index) + ']',
                            'typed_before': {'present': True, 'value': typed_value},
                            'typed_after': {'present': True, 'value': raw_value}, 'raw_value': raw_value})

    require(json.dumps(normalized, sort_keys=True) == json.dumps(raw, sort_keys=True),
            'metadata/rawMetadata disagree beyond approved typed normalization')
    return raw, changes


def unsigned_varint(value):
    output = bytearray()
    while value > 127:
        output.append((value & 127) | 128)
        value >>= 7
    return bytes(output) + bytes([value])


def bind_raw_metadata(artifact, md):
    """Known solc 0.8.28 runtime CBOR and one small UnixFS file, not general IPFS."""
    require(md['compiler']['version'] == '0.8.28+commit.7893614a', 'unexpected metadata compiler')
    raw = artifact['rawMetadata'].encode('utf-8')
    require(0 < len(raw) < 262144, 'raw metadata exceeds the bounded single-file layout')
    # UnixFS Data: Type=File, Data=<raw metadata>, filesize=<byte length>.
    unixfs = b'\x08\x02\x12' + unsigned_varint(len(raw)) + raw + b'\x18' + unsigned_varint(len(raw))
    # DAG-PB PBNode with only its Data field; no chunk links, modes or timestamps.
    node = b'\x0a' + unsigned_varint(len(unixfs)) + unixfs
    expected = hashlib.sha256(node).digest()
    code = bytes.fromhex(artifact['deployedBytecode']['object'].removeprefix('0x'))
    # Exactly: {"ipfs": h'1220<32 bytes>', "solc": h'00081c'}, followed by 0x0033.
    prefix = bytes.fromhex('a2646970667358221220')
    suffix = bytes.fromhex('64736f6c634300081c0033')
    require(len(code) >= 53, 'runtime artifact too short for known CBOR trailer')
    trailer = code[-53:]
    require(trailer[:len(prefix)] == prefix and trailer[-len(suffix):] == suffix,
            'runtime artifact does not use the exact known solc 0.8.28 CBOR layout')
    actual = trailer[len(prefix):len(prefix)+32]
    require(actual == expected, 'rawMetadata does not bind to saved runtime CBOR/IPFS digest')
    return {'raw_metadata': identity(raw), 'unixfs_layout': 'single File Data PBNode without links',
            'unixfs_node_bytes': len(node), 'unixfs_sha256': expected.hex(),
            'runtime_cbor_ipfs_digest': actual.hex(), 'runtime_cbor_trailer_hex': trailer.hex(),
            'scope': 'saved artifact runtime bytes only; not deployed or executed bytes'}


def verify(args, report):
    primary = {}
    for name, (blob, sha) in PRIMARY.items():
        raw = read_input(args.primary_dir / name, report)
        computed_blob = hashlib.sha1(b'blob ' + str(len(raw)).encode('ascii') + b'\0' + raw).hexdigest()
        require(computed_blob == blob and identity(raw)['sha256'] == sha, 'primary source pin: ' + name)
        primary[name] = raw.decode('utf-8')
        report['primary_sources'][name] = {'git_blob_sha1': computed_blob, **identity(raw)}

    raw = read_input(args.project / TEST, report)
    ledger = read_input(args.project / LEDGER, report)
    require(identity(raw)['sha256'] == RAW_TEST_SHA, 'unexpected raw test revision')
    require(identity(ledger)['sha256'] == LEDGER_SHA, 'unexpected raw ledger revision')
    require(identity(ledger)['keccak256'] == LEDGER_KECCAK, 'raw ledger Keccak mismatch')

    # Extract only the literal helper template; this is not a port of the Rust algorithm.
    templates = re.findall(r'r#"(\n\{helper_imports\}\n\ninterface \{vm_interface_name\} .*?)"#',
                           primary['deps.rs'], re.S)
    require(len(templates) == 1, 'expected one helper raw-string template')
    template = templates[0]
    require(template.count('{helper_imports}') == template.count('{vm_interface_name}') == 1,
            'unexpected template placeholders')
    # 49 is an observed HIR parameter. This verifier does not recompute Solar ordering.
    rendered = template.replace('{helper_imports}', '').replace('{vm_interface_name}', 'VmContractHelper49')
    rendered = rendered.replace('{{', '{').replace('}}', '}')
    old = b'new CuratorCarryLedger()'
    require(raw.count(old) == 1 and raw.count(b'new CuratorCarryLedger') == 1,
            'expected sole production-ledger creation expression')
    replacement = ('CuratorCarryLedger(payable(VmContractHelper49('
                   '0x7109709ECfa91a80626fF3989D68f67F5b1DD12D).deployCode({'
                   '_artifact: "' + ARTIFACT + '"})))').encode('utf-8')
    processed = raw.replace(old, replacement, 1) + rendered.encode('utf-8')
    actual = identity(processed)
    report['processed_identity'] = actual
    require(actual == {'bytes': 19262, 'sha256': PROCESSED_SHA, 'keccak256': PROCESSED_KECCAK},
            'reconstructed processed-input identity mismatch')
    with (args.output_dir / 'processed.sol').open('xb') as f:
        f.write(processed)
    report['transformation'] = {'observed_hir_parameter': 49, 'helper_imports': '',
                                'old_expression': old.decode(), 'new_expression': replacement.decode(),
                                'template_utf8': identity(template.encode('utf-8')),
                                'processed_output': 'processed.sol'}

    selected = {}
    artifacts = [('CarryFullCloseMaturityInvariantTest', 'out/CarryFullCloseMaturityInvariant.t.sol/CarryFullCloseMaturityInvariantTest.json'),
                 ('CarryFullCloseMaturityHandler', 'out/CarryFullCloseMaturityInvariant.t.sol/CarryFullCloseMaturityHandler.json'),
                 ('CuratorCarryLedger', 'out/CuratorCarryLedger.sol/CuratorCarryLedger.json')]
    for name, rel in artifacts:
        artifact = json.loads(read_input(args.project / rel, report))
        md, normalizations = metadata(artifact)
        report['typed_metadata_normalizations'][name] = normalizations
        source_hashes = {key: value['keccak256'] for key, value in md['sources'].items()}
        require(source_hashes[LEDGER] == '0x' + LEDGER_KECCAK, name + ': ledger metadata mismatch')
        if name != 'CuratorCarryLedger':
            require(source_hashes[TEST] == '0x' + PROCESSED_KECCAK, name + ': processed test metadata mismatch')
        # Source hashes above must pass before any raw-metadata/runtime binding.
        binding = bind_raw_metadata(artifact, md)
        selected[name] = artifact
        report['selected_artifacts'][name] = {'path': rel, 'metadata_source_hashes': source_hashes,
                                             'typed_metadata_normalizations': normalizations,
                                             'raw_metadata_runtime_binding': binding, 'bytecode': {}}
        for kind in ('bytecode', 'deployedBytecode'):
            code = bytes.fromhex(artifact[kind]['object'].removeprefix('0x'))
            require(bool(code), name + ': empty ' + kind)
            report['selected_artifacts'][name]['bytecode'][kind] = identity(code)

    # Corroboration from saved artifact runtime bytecode, not interface method declarations.
    code = bytes.fromhex(selected['CarryFullCloseMaturityInvariantTest']['deployedBytecode']['object'].removeprefix('0x'))
    constants = pushes(code)
    selector = keccak.new(digest_bits=256, data=b'deployCode(string)').digest()[:4]
    require(selector.hex() == '9a8325a0', 'selector mismatch')
    selector_hits = [p for p in constants if p['hex'] == '04d4192d' and p['following_hex'] == '60e51b']
    require(selector_hits and (0x04d4192d << 229) == (int.from_bytes(selector, 'big') << 224),
            'optimized selector PUSH/SHL not found')
    artifact_bytes = ARTIFACT.encode('ascii')
    require(len(artifact_bytes) == 58, 'artifact identifier length')
    chunks = [artifact_bytes[i:i+32].ljust(32, b'\0') for i in (0, 32)]
    chunk_hits = [[p for p in constants if int(p['hex'], 16) == int.from_bytes(chunk, 'big')] for chunk in chunks]
    require(all(chunk_hits), 'artifact identifier PUSH words not found')
    neighborhoods = [(s, a, b) for s in selector_hits for a in chunk_hits[0] for b in chunk_hits[1]
                     if s['pc'] < a['pc'] < b['pc'] <= s['pc'] + 256]
    require(neighborhoods, 'selector/artifact PUSH constants lack expected local order')
    report['push_corroboration'] = {'selector': selector.hex(), 'artifact_identifier': ARTIFACT,
                                  'artifact_identifier_bytes': 58, 'ordered_constant_groups': neighborhoods,
                                  'scope': 'static constants only; no runtime resolution or executed-byte identity'}
    for path, before in report['inputs'].items():
        require(identity(Path(path).read_bytes()) == before, 'input changed during verifier: ' + path)
    report['all_inputs_unchanged_after'] = True
    report['after_inputs'] = dict(report['inputs'])


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--primary-dir', required=True, type=Path)
    parser.add_argument('--project', required=True, type=Path)
    parser.add_argument('--output-dir', required=True, type=Path)
    args = parser.parse_args()
    args.output_dir.mkdir(parents=False, exist_ok=False)
    report = {'status': 'pending', 'command': sys.argv, 'inputs': {}, 'primary_sources': {},
              'selected_artifacts': {}, 'typed_metadata_normalizations': {}, 'runtime_execution_performed': False,
              'all_49_dependency_identities_proven': False, 'source_commit': COMMIT,
              'limitations': ['HIR49 observed, not recomputed', 'selected metadata and static bytecode only',
                              'runtime ledger resolver and executed bytes unproven']}
    code = 1
    try:
        verify(args, report)
        report['status'] = 'selected-processed-input-identity-matched'
        code = 0
    except Exception as exc:
        report['status'] = 'failed'
        report['error'] = type(exc).__name__ + ': ' + str(exc)
    finally:
        with (args.output_dir / 'result.json').open('x') as f:
            json.dump(report, f, indent=2, sort_keys=True)
            f.write('\n')
    return code


if __name__ == '__main__':
    sys.exit(main())
