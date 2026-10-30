#!/usr/bin/env python3
"""Read-only selected rawMetadata source consistency review. No compiler invocation."""
import argparse
import hashlib
import json
import math
import os
from pathlib import Path, PurePosixPath
import re
import stat
import sys

MAX_FILE = 16 * 1024 * 1024
MAX_ENTRIES = 256
PACKET = 'docs/experiments/carry-paired-artifact-review-20261030'
PREPARATION = 'docs/experiments/carry-maturity-acceptance-checks/extra-regressions/PREPARATION.json'
MANIFEST_SHA = '4d575a4030b9c86111e3114c5c16fc6053ac3c096da5f7adbbdcb999752325ad'
PREPARATION_SHA = '38d846129540c5cfe5cd2c36dfb1b3e0f861b3c2694818f5fa02ad120f7a6953'
HELPER_SHA = 'a5a01d490281a5db25f66b6eb719680284d84031daca583afc0193166e63e9ff'
LEDGER = 'contracts/vaults/CuratorCarryLedger.sol'
LIMITS = ['Metadata source consistency only.', 'Declared closure membership only; no complete compiler input or import-closure authentication.', 'No bytecode, metadata CID, compiler, runtime, deployed-state or native Keccak implementation authentication.', 'No Solidity parsing, compilation, solver, network or artifact execution.']

class Inconclusive(ValueError):
    pass

def need(value, message):
    if not value:
        raise Inconclusive(message)

def sha(data):
    return hashlib.sha256(data).hexdigest()

def unique(items):
    result = {}
    for key, value in items:
        need(key not in result, 'duplicate JSON object key: ' + key)
        result[key] = value
    return result

def finite_float(value):
    result = float(value)
    need(math.isfinite(result), 'nonfinite JSON float')
    return result

def strict_json(data):
    need(len(data) <= MAX_FILE, 'JSON byte bound exceeded')
    try:
        return json.loads(data, object_pairs_hook=unique, parse_float=finite_float,
                          parse_constant=lambda _: (_ for _ in ()).throw(Inconclusive('nonfinite JSON')))
    except Inconclusive:
        raise
    except (UnicodeError, ValueError, RecursionError) as exc:
        raise Inconclusive('invalid JSON') from exc

def path_key(value):
    need(isinstance(value, str) and 0 < len(value) <= 512, 'invalid source path')
    need('\\' not in value and '\x00' not in value, 'invalid path character')
    p = PurePosixPath(value)
    need(not p.is_absolute() and str(p) == value and all(x not in ('.', '..') for x in p.parts), 'noncanonical/escaping path')
    return value

def contained(root, relative):
    path_key(relative)
    root = Path(root)
    need(root.is_absolute() and root.is_dir() and not root.is_symlink(), 'invalid explicit root')
    # Root is a caller-selected trust boundary. Every descendant rejects symlinks.
    target = root.joinpath(*PurePosixPath(relative).parts)
    cursor = root
    for part in PurePosixPath(relative).parts:
        cursor = cursor / part
        need(not cursor.is_symlink(), 'symlink component: ' + relative)
    need(target.resolve().is_relative_to(root.resolve()), 'resolved path escape')
    return target

def read_file(path):
    try:
        before = path.lstat()
        need(stat.S_ISREG(before.st_mode), 'not regular file: ' + str(path))
        need(before.st_size <= MAX_FILE, 'stat byte bound exceeded')
        with path.open('rb') as stream:
            opened = os.fstat(stream.fileno())
            need((before.st_dev, before.st_ino) == (opened.st_dev, opened.st_ino), 'input changed before open')
            data = stream.read(MAX_FILE + 1)
            after = os.fstat(stream.fileno())
        need(len(data) <= MAX_FILE, 'read byte bound exceeded')
        need((opened.st_size, opened.st_mtime_ns) == (after.st_size, after.st_mtime_ns), 'input changed while reading')
        return data
    except OSError as exc:
        raise Inconclusive('missing/unreadable source: ' + str(path)) from exc

def authenticate(root, relative, expected):
    need(isinstance(expected, str) and re.fullmatch('[0-9a-f]{64}', expected), 'invalid SHA256 pin')
    data = read_file(contained(root, relative))
    need(sha(data) == expected, 'SHA256 mismatch: ' + relative)
    return data

def provider(root):
    data = authenticate(root, PACKET + '/diagnostics/selected_artifact_diagnostics.py', HELPER_SHA)
    namespace = {'__name__': 'pinned_diagnostics_helper'}
    exec(compile(data, 'SHA256:' + HELPER_SHA, 'exec'), namespace)
    digest, details = namespace['crypto_provider']()
    need(details['version'] == '3.23.0', 'unexpected Crypto version')
    return digest, details

def select_source(root, inputs, manifest, variant, path):
    if path == LEDGER:
        pin = manifest[variant]['ledger_source']
        return authenticate(inputs, pin['path'], pin['sha256']), 'selected_packet:' + pin['path']
    return read_file(contained(root, path)), 'explicit_worktree:' + path

def bind_entry(path, metadata_pin, frozen_pin, source, closure, digest):
    path_key(path)
    need(path in closure, 'source missing from declared closure: ' + path)
    need(isinstance(frozen_pin, dict), 'missing frozen source pin: ' + path)
    need(type(frozen_pin.get('bytes')) is int and frozen_pin['bytes'] == len(source), 'frozen source byte mismatch: ' + path)
    need(frozen_pin.get('sha256') == sha(source), 'frozen source SHA256 mismatch: ' + path)
    need(isinstance(metadata_pin, dict), 'metadata source descriptor missing')
    actual = '0x' + digest(source).hex()
    need(metadata_pin.get('keccak256') == actual, 'metadata Keccak mismatch: ' + path)
    return {'source_path': path, 'bytes': len(source), 'sha256': sha(source), 'metadata_keccak256': actual,
            'declared_closure_member': True, 'frozen_bytes_sha256_match': True, 'metadata_keccak_match': True}

def check(root):
    root = Path(root)
    inputs = contained(root, PACKET + '/inputs')
    manifest = strict_json(authenticate(inputs, 'manifest.json', MANIFEST_SHA))
    preparation = strict_json(authenticate(root, PREPARATION, PREPARATION_SHA))
    need(isinstance(manifest, dict) and set(manifest) == {'original', 'candidate'}, 'manifest variants invalid')
    closure_list = preparation.get('compiled_import_closure_files')
    need(isinstance(closure_list, list) and len(closure_list) == 126, 'declared closure count invalid')
    closure = {path_key(p) for p in closure_list}
    need(len(closure) == len(closure_list), 'duplicate closure path')
    digest, crypto = provider(root)
    authenticated = []
    artifacts = []
    for variant in ('original', 'candidate'):
        need(set(manifest[variant]) == {'ledger_source', 'ledger_artifact', 'facet_artifact'}, 'manifest selected files invalid')
        for kind in ('ledger_source', 'ledger_artifact', 'facet_artifact'):
            pin = manifest[variant][kind]
            data = authenticate(inputs, pin['path'], pin['sha256'])
            authenticated.append({'variant': variant, 'kind': kind, 'path': pin['path'], 'bytes': len(data), 'sha256': sha(data)})
            if kind == 'ledger_source':
                continue
            artifact = strict_json(data)
            need(isinstance(artifact, dict) and isinstance(artifact.get('rawMetadata'), str), 'missing rawMetadata')
            metadata = strict_json(artifact['rawMetadata'].encode('utf-8'))
            name = 'CuratorCarryLedger' if kind == 'ledger_artifact' else 'CuratorIncentiveFacet'
            target = {'contracts/vaults/' + name + '.sol': name}
            need(metadata.get('settings', {}).get('compilationTarget') == target, 'compilationTarget mismatch')
            sources = metadata.get('sources')
            need(isinstance(sources, dict) and len(sources) <= MAX_ENTRIES, 'metadata source bound/type invalid')
            need(len(sources) == (8 if kind == 'ledger_artifact' else 42), 'selected source entry count mismatch')
            frozen = preparation.get(variant + '_files')
            need(isinstance(frozen, dict), 'missing variant source pins')
            records = []
            for path, descriptor in sorted(sources.items()):
                path_key(path)
                source, selection = select_source(root, inputs, manifest, variant, path)
                record = bind_entry(path, descriptor, frozen.get(path), source, closure, digest)
                record['source_selection'] = selection
                records.append(record)
            artifacts.append({'variant': variant, 'artifact': name, 'compilation_target': target, 'entries': records})
    paths = {r['source_path'] for a in artifacts for r in a['entries']}
    count = sum(len(a['entries']) for a in artifacts)
    need(count == 100 and len(paths) == 43, 'aggregate entry counts mismatch')
    # Origins may differ independently; compare byte/hash pin values only.
    differing = sorted(p for p in paths if any(preparation['original_files'][p][k] != preparation['candidate_files'][p][k] for k in ('bytes', 'sha256')))
    need(differing == [LEDGER], 'unexpected selected variant pin differences')
    return {'status': 'PASS', 'scope': 'metadata source consistency only', 'manifest_sha256': MANIFEST_SHA,
            'preparation_sha256': PREPARATION_SHA, 'helper_sha256': HELPER_SHA, 'crypto_provider': crypto,
            'explicit_worktree_root': str(root), 'authenticated_selected_inputs': authenticated,
            'declared_closure_count': len(closure), 'checked_entries': count, 'unique_source_paths': len(paths),
            'variant_byte_sha_pin_differences': differing, 'artifacts': artifacts, 'limits': LIMITS}

def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument('--source-root', required=True, type=Path)
    args = p.parse_args()
    try:
        result = check(args.source_root)
    except (Inconclusive, KeyError, TypeError, AttributeError, RecursionError) as exc:
        print(json.dumps({'status': 'INCONCLUSIVE', 'error': str(exc), 'limits': LIMITS}, indent=2))
        return 2
    print(json.dumps(result, indent=2, sort_keys=True))
    return 0

if __name__ == '__main__':
    sys.exit(main())
