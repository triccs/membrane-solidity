#!/usr/bin/env python3
"""Verify saved native receipt/artifact consistency, never executed-byte identity.

No compiler, Forge, network or EVM calls. Runtime metadata binds saved templates;
installation, immutable patching and execution provenance remain separate.
"""
import argparse
import hashlib
import importlib.util
import json
from pathlib import Path
import re
import sys

HELPER_SHA = '8b5e101313e1b61313cebc7093464d30cc6a4caa212ff7c6bb57a71ea1b08b8a'
MANIFEST_SHA = '44c1c98777cd7c23c25647d7ff61cb22ac7f86e4f85e4d06d4a63d6c11b5c51a'
FORGE_SHA = 'f5457831a5740157932b8324cb8fd05390941ad23ef0db092acd074f1753bd07'
FORGE = '/Users/EBmic/.foundry/bin/forge'
NATIVE_ENV = {'FOUNDRY_DYNAMIC_TEST_LINKING': 'false'}
REMAPPINGS = [':@openzeppelin/contracts-upgradeable/=lib/openzeppelin-contracts-upgradeable/contracts/',
              ':@openzeppelin/contracts/=lib/openzeppelin-contracts/contracts/',
              ':forge-std/=lib/forge-std/src/',
              ':openzeppelin-contracts/=lib/openzeppelin-contracts/contracts/']
SUITES = {'CuratorCarryLedgerTest': ('test/CuratorCarryLedger.t.sol', 34),
          'CarryFullCloseMaturityEquivalenceTest': ('test/CarryFullCloseMaturityEquivalence.t.sol', 8),
          'CarryFullCloseMaturityInvariantTest': ('test/CarryFullCloseMaturityInvariant.t.sol', 7)}
ARTIFACTS = [('test/CarryFullCloseMaturityInvariant.t.sol', 'CarryFullCloseMaturityInvariantTest'),
             ('test/CarryFullCloseMaturityInvariant.t.sol', 'CarryFullCloseMaturityHandler'),
             ('contracts/vaults/CuratorCarryLedger.sol', 'CuratorCarryLedger'),
             ('test/CuratorCarryLedger.t.sol', 'CuratorCarryLedgerTest'),
             ('test/CarryFullCloseMaturityEquivalence.t.sol', 'CarryFullCloseMaturityEquivalenceTest')]
NATIVE_ERROR_DOCS = {
    'FailedDeployment()': [{'details': 'The deployment failed.'}],
    'InsufficientBalance(uint256,uint256)': [
        {'details': 'The ETH balance of the account is not enough to perform the operation.'}],
}


def require(condition, message):
    if not condition:
        raise ValueError(message)


def sha(raw):
    return hashlib.sha256(raw).hexdigest()


def same(left, right):
    return json.dumps(left, sort_keys=True) == json.dumps(right, sort_keys=True)


def read(path, report):
    raw = path.read_bytes()
    report['checked_files'][str(path.resolve())] = {'bytes': len(raw), 'sha256': sha(raw)}
    return raw


def native_metadata_adapter(artifact, name):
    """One observed typed omission for one exact compilation target only."""
    if name != 'CuratorCarryLedgerTest':
        return artifact, []
    typed = artifact['metadata']
    typed = json.loads(typed) if isinstance(typed, str) else typed
    raw = json.loads(artifact['rawMetadata'])
    target = {'test/CuratorCarryLedger.t.sol': 'CuratorCarryLedgerTest'}
    require(same(typed['settings']['compilationTarget'], target)
            and same(raw['settings']['compilationTarget'], target), 'native adapter compilation target differs')
    require('errors' not in typed['output']['devdoc'], 'native adapter refuses present typed error documentation')
    require(same(raw['output']['devdoc'].get('errors'), NATIVE_ERROR_DOCS),
            'native adapter requires the exact observed two-error documentation map')
    adapted = json.loads(json.dumps(artifact))
    adapted_typed = json.loads(json.dumps(typed))
    adapted_typed['output']['devdoc']['errors'] = json.loads(json.dumps(NATIVE_ERROR_DOCS))
    adapted['metadata'] = adapted_typed
    # rawMetadata is not reserialized; its exact bytes remain the CBOR binding input.
    require(adapted['rawMetadata'] == artifact['rawMetadata'], 'native adapter changed raw metadata')
    return adapted, [{'path': '$.output.devdoc.errors', 'typed_before': {'present': False},
                      'typed_after': {'present': True, 'value': NATIVE_ERROR_DOCS},
                      'raw_value': raw['output']['devdoc']['errors'],
                      'scope': 'exact native CuratorCarryLedgerTest target only'}]


def source_signatures(raw):
    # Deliberately restricted to these pinned suites' primitive-parameter functions.
    declarations = re.findall(r'\bfunction\s+((?:test\w*|invariant_\w*))\s*\(([^)]*)\)', raw.decode())
    signatures = []
    for name, params in declarations:
        types = []
        for param in params.split(',') if params.strip() else []:
            match = re.fullmatch(r'\s*(u?int(?:8|16|32|64|128|256)?)\s+\w+\s*', param)
            require(match is not None, 'unknown test parameter syntax: ' + param)
            types.append({'uint': 'uint256', 'int': 'int256'}.get(match[1], match[1]))
        signatures.append(name + '(' + ','.join(types) + ')')
    require(len(signatures) == len(set(signatures)), 'duplicate source test signature')
    return set(signatures)


def verify(args, report):
    helper_path = Path(__file__).resolve().parents[1] / 'carry-maturity-preprocessor-identity/verify_identity.py'
    helper_raw = read(helper_path, report)
    require(sha(helper_raw) == HELPER_SHA, 'pinned identity helper changed; refusing import')
    spec = importlib.util.spec_from_file_location('pinned_carry_identity', helper_path)
    helper = importlib.util.module_from_spec(spec)
    # Avoid creating pycache artifacts during this read-only verification.
    previous = sys.dont_write_bytecode
    try:
        sys.dont_write_bytecode = True
        spec.loader.exec_module(helper)
    finally:
        sys.dont_write_bytecode = previous
    identity, reconcile, bind = helper.identity, helper.metadata, helper.bind_raw_metadata

    manifest_raw = read(args.manifest, report)
    require(sha(manifest_raw) == MANIFEST_SHA, 'manifest pin mismatch')
    manifests = json.loads(manifest_raw)
    receipt = args.receipt_dir.resolve()
    run = json.loads(read(receipt / 'result.json', report))
    require(run['variant'] in ('original', 'candidate'), 'unknown variant')
    require(run['mode'] in ('all49', 'focused10k'), 'unknown mode')
    full = run['mode'] == 'all49'
    count = 49 if full else 8
    selected = set(SUITES) if full else {'CarryFullCloseMaturityEquivalenceTest'}
    require(run['executed'] is True and run['exit_code'] == 0 and run['disk_guard_abort'] is False, 'run failed/not executed/guard-aborted')
    require(run['all_inputs_unchanged_after'] is True, 'runner input postcheck failed')
    require(all(type(run[key]) is int for key in ('exit_code', 'pass_lines', 'fail_lines', 'skip_lines', 'expected_functions', 'disk_guard_bytes', 'minimum_free_bytes')), 'noninteger runner counters')
    require(run['pass_lines'] == count and run['fail_lines'] == run['skip_lines'] == 0, 'reported test counts differ')
    require(run['expected_functions'] == count, 'reported expected function count differs')
    require(run['inherited_config_override_keys'] == [], 'inherited Foundry config overrides')
    require(same(run['diagnostic_environment_difference'], NATIVE_ENV), 'native environment differs')
    selector = ('^(CuratorCarryLedgerTest|CarryFullCloseMaturityEquivalenceTest|CarryFullCloseMaturityInvariantTest)$'
                if full else '^CarryFullCloseMaturityEquivalenceTest$')
    command = [FORGE, 'test', '--offline', '-j', '1', '--fuzz-seed', '0x5c3', '--fuzz-runs',
               '256' if full else '10000', '--match-contract', selector, '-vv']
    require(run['command'] == command, 'exact command mismatch')
    require(run['forge_sha256_before'] == run['forge_sha256_after'] == FORGE_SHA, 'runner Forge digest mismatch')
    require(run['manifest_sha256'] == MANIFEST_SHA, 'runner manifest differs')
    require(run['disk_guard_bytes'] == 1610612736 and run['minimum_free_bytes'] >= 1610612736, 'invalid disk guard receipt')
    origin = Path(run['receipt_directory'])
    require(origin.is_absolute() and run['cwd'] == str(origin / 'project'), 'recorded cwd/receipt relation differs')
    report['receipt_provenance'] = {'recorded_directory': str(origin), 'local_directory': str(receipt),
                                    'command': command, 'environment_difference': NATIVE_ENV,
                                    'scope': 'recorded serial-run provenance supplied separately by parent'}
    launch = json.loads(read(receipt / 'launch.json', report))
    for key in ('variant', 'mode', 'command', 'cwd', 'diagnostic_environment_difference', 'manifest_sha256',
                'before_sha256', 'source_template_sha256', 'config_identity_sha256', 'forge_sha256_before'):
        require(same(launch[key], run[key]), 'launch/result disagreement: ' + key)

    files = manifests[run['variant']]
    require(len(files) == 40, 'not the exact forty-file unit')
    expected_hashes = {rel: item['sha256'] for rel, item in files.items()}
    for key in ('before_sha256', 'after_sha256', 'source_template_sha256'):
        require(same(run[key], expected_hashes), 'runner source map differs: ' + key)
    configs = {rel: files[rel]['sha256'] for rel in ('foundry.toml', 'remappings.txt', 'foundry.lock')}
    require(same(run['config_identity_sha256'], configs), 'config identities differ')
    source_paths = {rel for rel in files if rel.endswith('.sol')}
    require(len(source_paths) == 37 and set(files) - source_paths == set(configs), 'source/config inventory shape differs')
    compiled_sources = source_paths if full else source_paths - {'test/CarryFullCloseMaturityInvariant.t.sol'}
    require(len(compiled_sources) == (37 if full else 36), 'compiled-source subset shape differs')
    project = receipt / 'project'
    actual = {str(p.relative_to(project)) for p in project.rglob('*')
              if p.is_file() and p.relative_to(project).parts[0] not in ('out', 'cache')}
    require(actual == set(files), 'source/config inventory differs')
    sources = {}
    for rel, item in files.items():
        path = project / rel
        require(not any(p.is_symlink() for p in (path, *path.parents) if p != project.parent), 'symlink input: ' + rel)
        raw = read(path, report)
        require(len(raw) == item['bytes'] and sha(raw) == item['sha256'], 'input pin differs: ' + rel)
        if rel in source_paths:
            sources[rel] = raw

    expected_tests = {suite: source_signatures(sources[SUITES[suite][0]]) for suite in selected}
    for suite, signatures in expected_tests.items():
        require(len(signatures) == SUITES[suite][1], 'unexpected source test count: ' + suite)
    raw_log = read(receipt / 'forge.log', report)
    require(sha(raw_log) == run['log_sha256'], 'raw log digest mismatch')
    log = raw_log.decode('utf-8')
    require(len(re.findall(r'^\[PASS\]', log, re.M)) == count, 'actual PASS count differs')
    require(not re.search(r'^\[(?:FAIL|SKIP)', log, re.M), 'actual failure/skip present')
    require(run['summary'] == [line for line in log.splitlines() if line.startswith(('Ran ', 'Suite result:'))], 'summary differs from log')
    seen, suites_seen, current = set(), set(), None
    for line in log.splitlines():
        suite = re.fullmatch(r'Ran (\d+) tests? for ([^:]+):(\w+)', line)
        if suite:
            current = suite[3]
            require(current in selected and current not in suites_seen, 'unknown/duplicate log suite')
            require(suite[2] == SUITES[current][0] and int(suite[1]) == len(expected_tests[current]), 'suite source/count differs')
            suites_seen.add(current)
        elif line.startswith('[PASS]'):
            match = re.match(r'^\[PASS\] ([A-Za-z_][A-Za-z_0-9]*\([^)]*\))(?: |$)', line)
            require(match is not None and current in selected, 'unparsed/unscoped PASS line')
            key = (current, match[1])
            require(match[1] in expected_tests[current] and key not in seen, 'unexpected/duplicate test name')
            if match[1].startswith('testFuzz'):
                runs = re.search(r'\(runs: (\d+),', line)
                require(runs is not None and int(runs[1]) == (256 if full else 10000), 'actual fuzz-run count differs')
            if match[1].startswith('invariant_'):
                workload = re.search(r'\(runs: (\d+), calls: (\d+), reverts: (\d+)\)', line)
                require(full and workload is not None and tuple(map(int, workload.groups())) == (256, 12800, 0),
                        'actual invariant workload differs: expected runs=256,calls=12800,reverts=0')
            seen.add(key)
    require(suites_seen == selected and seen == {(s, t) for s, tests in expected_tests.items() for t in tests}, 'selected test names incomplete')
    report['verified_tests'] = {suite: sorted(tests) for suite, tests in expected_tests.items()}

    out = project / 'out'
    require(not any(p.stem.startswith('VmContractHelper') for p in out.rglob('*.json')), 'dynamic VmContractHelper artifact present')
    if not full:
        require(not (out / 'CarryFullCloseMaturityInvariant.t.sol').exists(), 'focused mode unexpectedly compiled invariant artifacts')
    union = set()
    artifacts = ARTIFACTS if full else ARTIFACTS[2:]
    for source, name in artifacts:
        path = out / Path(source).name / (name + '.json')
        artifact = json.loads(read(path, report))
        adapted, native_changes = native_metadata_adapter(artifact, name)
        md, changes = reconcile(adapted)
        require(md['compiler'] == {'version': '0.8.28+commit.7893614a'}, 'compiler differs: ' + name)
        require(md['language'] == 'Solidity' and md['version'] == 1, 'metadata language/version differs')
        settings = {'remappings': REMAPPINGS, 'optimizer': {'enabled': True, 'runs': 200},
                    'metadata': {'bytecodeHash': 'ipfs'}, 'compilationTarget': {source: name},
                    'evmVersion': 'prague', 'libraries': {}, 'viaIR': True}
        require(same(md['settings'], settings), 'exact settings differ: ' + name)
        hashes = {}
        for rel, metadata_source in md['sources'].items():
            require(rel in compiled_sources, 'source outside expected compiled subset: ' + rel)
            value = '0x' + identity(sources[rel])['keccak256']
            require(metadata_source['keccak256'] == value, 'raw native source Keccak mismatch: ' + name + ':' + rel)
            hashes[rel] = value
        require(source in hashes, 'compilation target source absent')
        union.update(hashes)
        binding = bind(artifact, md)
        bytecodes = {}
        for kind in ('bytecode', 'deployedBytecode'):
            require(not artifact[kind].get('linkReferences'), 'unexpected bytecode library links')
            code = bytes.fromhex(artifact[kind]['object'].removeprefix('0x'))
            require(bool(code), 'empty bytecode: ' + name)
            bytecodes[kind] = identity(code)
        immutables = artifact['deployedBytecode'].get('immutableReferences', {})
        for entries in immutables.values():
            for entry in entries:
                require(set(entry) == {'start', 'length'} and type(entry['start']) is int
                        and type(entry['length']) is int and entry['start'] >= 0 and entry['length'] > 0
                        and entry['start'] + entry['length'] <= bytecodes['deployedBytecode']['bytes'], 'invalid immutable template range')
        report['selected_artifacts'][name] = {'file': str(path), 'source_keccak256': hashes,
                                            'metadata_normalizations': changes,
                                            'native_metadata_normalizations': native_changes, 'settings': settings,
                                            'raw_metadata_binding': binding, 'bytecodes': bytecodes,
                                            'immutableReferences': immutables,
                                            'scope': 'saved runtime template consistency, not installed runtime equality'}
    require(union == compiled_sources, 'selected metadata union differs from expected compiled subset')

    build_paths = sorted((out / 'build-info').glob('*.json'))
    report['build_info'] = {'available': bool(build_paths), 'files': []}
    for path in build_paths:
        data = json.loads(read(path, report))
        require(set(data) == {'id', 'source_id_to_path', 'language'} and data['id'] == path.stem
                and data['language'] == 'Solidity', 'unknown build-info shape')
        graph = data['source_id_to_path']
        require(set(graph) == {str(n) for n in range(len(compiled_sources))} and set(graph.values()) == compiled_sources,
                'build-info source graph differs')
        report['build_info']['files'].append({'path': str(path), 'source_id_to_path': graph})
    for path, before in list(report['checked_files'].items()):
        raw = Path(path).read_bytes()
        require({'bytes': len(raw), 'sha256': sha(raw)} == before, 'checked input changed during verification: ' + path)
    report.update(variant=run['variant'], mode=run['mode'], pinned_source_count=37,
                  compiled_source_count=len(compiled_sources), input_count=40,
                  pass_count=count, all_checked_files_unchanged_after=True,
                  status='saved-native-receipt-and-runtime-templates-consistent')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--receipt-dir', required=True, type=Path)
    parser.add_argument('--manifest', required=True, type=Path)
    parser.add_argument('--output', required=True, type=Path)
    args = parser.parse_args()
    # Reserve an exclusive output before reading inputs; never overwrite an epoch.
    with args.output.open('x') as output:
        report = {'status': 'pending', 'command': sys.argv, 'checked_files': {}, 'selected_artifacts': {},
                  'runtime_execution_performed': False, 'installed_runtime_equality_proven': False,
                  'limitations': ['saved runtime templates only; immutable installation not checked',
                                  'execution/serial-run provenance requires separate parent evidence',
                                  'not authentication of all project artifacts or prior dynamic runs']}
        code = 1
        try:
            verify(args, report)
            code = 0
        except Exception as exc:
            report.update(status='failed', error=type(exc).__name__ + ': ' + str(exc))
        json.dump(report, output, indent=2, sort_keys=True)
        output.write('\n')
    return code


if __name__ == '__main__':
    sys.exit(main())
