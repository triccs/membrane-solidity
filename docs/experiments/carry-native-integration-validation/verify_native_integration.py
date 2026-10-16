#!/usr/bin/env python3
"""Read-only broader saved-receipt/template checks, not executed-runtime identity."""
import argparse
import hashlib
import importlib.util
import json
from pathlib import Path
import re
import sys

REPO = Path('/Users/EBmic/membrane-solidity/.claude/worktrees/cs3-stage5-source-conservation')
HELPER = REPO / 'docs/experiments/carry-maturity-preprocessor-identity/verify_identity.py'
HELPER_SHA = '8b5e101313e1b61313cebc7093464d30cc6a4caa212ff7c6bb57a71ea1b08b8a'
NATIVE = REPO / 'docs/experiments/carry-native-maturity-validation/verify_native.py'
NATIVE_SHA = '01ee275034332006c4c29d23be8f70b6c9323193a1c08d4785a4d4f4c550221d'
MANIFEST_SHA = '28b3202cc47c6a46ad4ecbe65ba3c96b443ab2ef94d0b5992ec9b257e18d28e0'
FORGE_SHA = 'f5457831a5740157932b8324cb8fd05390941ad23ef0db092acd074f1753bd07'
FORGE = '/Users/EBmic/.foundry/bin/forge'
SUITES = {
    'CS3MockTransmuterIdentityTest': ('test/CS3MockTransmuterIdentity.t.sol', 7),
    'CdpTest': ('test/Cdp.t.sol', 130), 'CarrySpineTest': ('test/CarrySpine.t.sol', 10),
    'CarrySpineWithdrawPokeTest': ('test/CarrySpine.t.sol', 5),
    'CS3ContainmentTest': ('test/CS3Containment.t.sol', 15),
    'CS3CoverageGasTest': ('test/CS3CoverageGas.t.sol', 5),
    'CdpRouterTest': ('test/CdpRouter.t.sol', 24),
    'ContainmentChainRecallTest': ('test/regression/ContainmentChainRecall.t.sol', 16),
    'CuratorCarryLedgerTest': ('test/CuratorCarryLedger.t.sol', 34),
    'CarryFullCloseMaturityEquivalenceTest': ('test/CarryFullCloseMaturityEquivalence.t.sol', 8),
    'CarryStage5CompositionInvariantTest': ('test/CarryStage5CompositionInvariant.t.sol', 12),
    'R15ObservedExposureTest': ('test/regression/R15ObservedExposure.t.sol', 10),
    'R15TrackedAumTest': ('test/regression/R15TrackedAum.t.sol', 1),
    'R22AllocatorCostBasisTest': ('test/regression/R22AllocatorCostBasis.t.sol', 7),
}
SELECTOR = '^(' + '|'.join(SUITES) + ')$'
# Exact raw maps observed in the broader native artifacts; no general NatSpec repair.
STATE_VARIABLE_DOCS = {
    'CS3CoverageGasTest': {
        'VENUE_VIEW_GAS_LIMIT': {'details': '`Cdp.VENUE_VIEW_GAS_LIMIT` (Cdp.sol:209) — the budget under test.'},
        'coolSet': {'details': 'Accounts to re-cool before every headline measurement.'},
    },
    'ContainmentChainRecallTest': {
        'DIRECT_DV_STAKE': {'details': 'A direct-to-DeploymentVault position remains possible outside the      carry path. It cannot self-register for coverage once allocator      auto-binding is wired.'},
    },
    'R15TrackedAumTest': {
        'VAULT_ALLOCATOR': {'details': "The vault's OWN MetaMorpho-style reallocation role (`setIsAllocator`      / `setSupplyQueue`). Renamed from `ALLOCATOR` to keep it visibly      distinct from the `CuratorAllocator` protocol organ above — the two      are unrelated, and conflating them is exactly the confusion the      organ's NatSpec warns about."},
    },
}


def require(ok, message):
    if not ok:
        raise ValueError(message)


def digest(path):
    value = hashlib.sha256()
    with path.open('rb') as stream:
        for chunk in iter(lambda: stream.read(65536), b''):
            value.update(chunk)
    return value.hexdigest()


def checked(path, report):
    require(path.is_file(), 'missing checked file: ' + str(path))
    key = str(path.resolve())
    identity = {'bytes': path.stat().st_size, 'sha256': digest(path)}
    previous = report['checked_files'].get(key)
    if previous is not None:
        require(previous == identity, 'checked file changed since first observation: ' + key)
    else:
        report['checked_files'][key] = identity


def load(path, report):
    checked(path, report)
    return json.loads(path.read_text())


def module(path, pin, name, report):
    checked(path, report)
    require(digest(path) == pin, 'helper pin differs: ' + name)
    spec = importlib.util.spec_from_file_location(name, path)
    result = importlib.util.module_from_spec(spec)
    previous = sys.dont_write_bytecode
    try:
        sys.dont_write_bytecode = True
        spec.loader.exec_module(result)
    finally:
        sys.dont_write_bytecode = previous
    return result


def state_variable_metadata_adapter(artifact, name):
    """Repair only absent typed stateVariables for three exact observed targets."""
    if name not in STATE_VARIABLE_DOCS:
        return artifact, []
    typed = artifact['metadata']
    typed = json.loads(typed) if isinstance(typed, str) else typed
    raw = json.loads(artifact['rawMetadata'])
    target = {SUITES[name][0]: name}
    require(typed['settings']['compilationTarget'] == raw['settings']['compilationTarget'] == target,
            'state-variable adapter compilation target differs')
    devdoc = typed['output']['devdoc']
    require(type(devdoc) is dict and 'stateVariables' not in devdoc,
            'state-variable adapter refuses present/malformed typed documentation')
    require(raw['output']['devdoc'].get('stateVariables') == STATE_VARIABLE_DOCS[name],
            'state-variable adapter requires exact observed raw map: ' + name)
    adapted = json.loads(json.dumps(artifact))
    adapted['metadata'] = json.loads(json.dumps(typed))
    adapted['metadata']['output']['devdoc']['stateVariables'] = json.loads(json.dumps(STATE_VARIABLE_DOCS[name]))
    require(adapted['rawMetadata'] == artifact['rawMetadata'], 'state-variable adapter changed raw metadata')
    return adapted, [{'path': '$.output.devdoc.stateVariables', 'typed_before': {'present': False},
                      'typed_after': {'present': True, 'value': STATE_VARIABLE_DOCS[name]},
                      'raw_value': raw['output']['devdoc']['stateVariables'],
                      'scope': 'exact broader native target only: ' + name}]


def abi_type(value):
    kind = value['type']
    return '(' + ','.join(abi_type(x) for x in value['components']) + ')' + kind[5:] if kind.startswith('tuple') else kind


def log_lines(paths, report):
    total = 0
    for path in paths:
        checked(path, report)
        with path.open('rb') as stream:
            while True:
                raw = stream.readline(65537)
                if not raw:
                    break
                total += len(raw)
                require(len(raw) <= 65536 and total <= 67108864, 'log parse bound exceeded')
                yield raw.decode('utf-8').rstrip('\r\n')


def verify(args, report):
    helpers_root = args.helpers_root.resolve()
    helper = module(helpers_root / HELPER.relative_to(REPO), HELPER_SHA, 'published_carry_identity', report)
    native = module(helpers_root / NATIVE.relative_to(REPO), NATIVE_SHA, 'published_native_adapter', report)
    receipt = args.receipt_dir.resolve()
    project = receipt / 'project'
    run, launch = load(receipt / 'result.json', report), load(receipt / 'launch.json', report)
    for key in ('exit_code', 'test_process_exit_code', 'expected_test_count', 'pass_lines', 'fail_lines', 'skip_lines', 'cancellation_signal_count'):
        require(type(run[key]) is int, 'noninteger receipt field: ' + key)
    require(run['exit_code'] == 0 and run['test_process_exit_code'] == 0 and run['test_execution_started'] is True, 'test run not successful')
    require(run['resource_abort'] is False and run.get('cancelled', False) is False, 'resource/cancellation abort')
    require(run['owned_groups_confirmed_gone'] is True and run['terminal_cancellation_cutoff_sealed'] is True, 'group cleanup/cancellation cutoff unproven')
    require(run['cancellation_signal_count'] == 0 and run['cancellation_signals'] == [], 'pre-cutoff cancellation recorded')
    require(run['log_parse_complete'] is True and run['log_parse_bound_exceeded'] is False and not run.get('counts_are_partial', False), 'incomplete bounded parse')
    require(run['expected_test_count'] == 284 and run['observed_selection_matches_expected'] is True, 'selection expectation mismatch')
    require(run['pass_lines'] == 284 and run['fail_lines'] == run['skip_lines'] == 0, 'reported outcomes differ')
    require(run['build_mode'] == 'native diagnostic; dynamic_test_linking=false' and run['preflight_complete'] is True, 'native preflight not established')
    require(run['inherited_override_keys'] == [] and run['acceptance_claim'] is False and run['gas_comparison_claim'] is False, 'scope/override differs')
    limits = {'disk_free_bytes': 1610612736, 'prelaunch_memory_free_percent': 25, 'live_memory_free_percent': 15,
              'process_group_rss_bytes': 2147483648, 'poll_seconds': 0.2}
    require(run['limits'] == limits and run['host_ram_bytes'] == 8589934592, 'operational limits differ')
    require(run['minimum_free_bytes'] >= limits['disk_free_bytes'] and run['minimum_memory_free_percent'] >= 15
            and run['peak_process_group_rss_bytes'] <= limits['process_group_rss_bytes'], 'recorded resource threshold breached')
    require(run['executables_before_sha256'] == run['executables_after_sha256'] and run['executables_before_sha256']['forge'] == FORGE_SHA, 'executable hashes differ')
    command = [FORGE, 'test', '--offline', '-j', '1', '--fuzz-seed', '0x5c3', '--fuzz-runs', '256', '--match-contract', SELECTOR, '-vv']
    require(run['command'] == launch['command'] == command, 'exact test command differs')
    for key in ('receipt_directory', 'build_mode', 'manifest_sha256', 'before_sha256', 'template_before_sha256',
                'config_before_sha256', 'executables_before_sha256', 'import_resolution_sha256'):
        require(run[key] == launch[key], 'launch/result difference: ' + key)
    manifest_path = args.manifest.resolve()
    data = load(manifest_path, report)
    require(digest(manifest_path) == run['manifest_sha256'] == MANIFEST_SHA, 'manifest pin differs')
    files = data['source_config_sha256']
    require(len(files) == 1445, 'not the frozen 1445 inputs')
    for key in ('before_sha256', 'after_sha256', 'template_before_sha256', 'template_after_sha256'):
        require(run[key] == files, 'input map differs: ' + key)
    require(run['all_inputs_unchanged_after'] is True and run['template_unchanged_after'] is True, 'input postchecks failed')
    configs = {k: files[k] for k in ('foundry.toml', 'remappings.txt', 'foundry.lock')}
    require(run['config_before_sha256'] == configs and run['canonical_config_before_sha256'] == run['canonical_config_after_sha256'] == configs, 'config pin map differs')
    actual = {str(p.relative_to(project)) for p in project.rglob('*') if p.is_file() and p.relative_to(project).parts[0] not in ('out', 'cache')}
    require(actual == set(files), 'project inventory differs')
    for rel, pin in files.items():
        path = project / rel
        require(not Path(rel).is_absolute() and '..' not in Path(rel).parts and not any(x.is_symlink() for x in (path, *path.parents)), 'unsafe/symlink input')
        checked(path, report)
        require(digest(path) == pin, 'project input pin differs: ' + rel)
    require(files['contracts/vaults/CuratorCarryLedger.sol'] == '49d785b0ec4081db10e018ccf6824dd8907dc0881e2b65c9cc135adf57cc0c13', 'candidate Ledger differs')
    origin = Path(run['receipt_directory'])
    require(origin.is_absolute(), 'recorded receipt path is not absolute')
    phases = run['phases']
    require([p['label'] for p in phases] == ['config-default', 'config-native', 'config-canonical', 'forge-test'], 'phase set/order differs')
    for phase in phases:
        expected_cwd = data['canonical_root'] if phase['label'] == 'config-canonical' else str(origin / 'project')
        require(phase['cwd'] == expected_cwd, 'recorded phase cwd differs')
        require(phase['started'] is True and phase['exit_code'] == 0, 'phase failed')
        for suffix in ('stdout', 'stderr'):
            path = receipt / (phase['label'] + '.' + suffix)
            checked(path, report)
            require(digest(path) == phase[suffix + '_sha256'], 'phase log hash differs')
        require(phase['command'] == (command if phase['label'] == 'forge-test' else [FORGE, 'config', '--json']), 'phase command differs')
    default, effective, canonical = [load(receipt / (name + '.stdout'), report) for name in ('config-default', 'config-native', 'config-canonical')]
    require(set(default) == set(effective) and {k for k in default if default[k] != effective[k]} == {'dynamic_test_linking'}, 'native/default config changes differ')
    require(default['dynamic_test_linking'] is True and effective['dynamic_test_linking'] is False, 'effective build mode differs')
    require(set(canonical) == set(default) and {k for k in default if default[k] != canonical[k]} <= {'remappings'}, 'canonical effective settings differ')
    require(len(effective) == run['effective_config_key_count'], 'effective key count differs')
    graph = load(receipt / 'import-resolution.json', report)
    require(digest(receipt / 'import-resolution.json') == run['import_resolution_sha256'], 'import graph hash differs')
    report['import_graph_scope'] = graph['scope']
    out = project / 'out'
    require(not any(p.stem.startswith('VmContractHelper') for p in out.rglob('*.json')), 'dynamic helper artifact present')
    artifacts = [(source, name) for name, (source, _) in SUITES.items()] + [('contracts/vaults/CuratorCarryLedger.sol', 'CuratorCarryLedger')]
    expected, source_union = {}, set()
    for source, name in artifacts:
        path = out / Path(source).name / (name + '.json')
        artifact = load(path, report)
        adapted, native_changes = native.native_metadata_adapter(artifact, name)
        adapted, state_variable_changes = state_variable_metadata_adapter(adapted, name)
        md, changes = helper.metadata(adapted)
        require(md['compiler'] == {'version': '0.8.28+commit.7893614a'} and md['language'] == 'Solidity' and md['version'] == 1, 'compiler/schema differs: ' + name)
        settings = {'remappings': sorted(':' + x if not x.startswith(':') else x for x in effective['remappings']),
                    'optimizer': {'enabled': True, 'runs': 200}, 'metadata': {'bytecodeHash': 'ipfs'},
                    'compilationTarget': {source: name}, 'evmVersion': 'prague', 'libraries': {}, 'viaIR': True}
        require(md['settings'] == settings, 'exact native settings differ: ' + name)
        hashes = {}
        for rel, item in md['sources'].items():
            require(rel in files and rel.endswith('.sol'), 'unlisted metadata source: ' + rel)
            value = '0x' + helper.identity((project / rel).read_bytes())['keccak256']
            require(item['keccak256'] == value, 'metadata source Keccak differs: ' + name + ':' + rel)
            hashes[rel] = value
        require(source in hashes, 'target source absent from metadata')
        source_union.update(hashes)
        record = {'artifact': str(path), 'source_keccak256': hashes, 'normalizations': changes,
                  'native_adapter': native_changes, 'state_variable_adapter': state_variable_changes, 'linkReferences': {k: artifact[k].get('linkReferences', {}) for k in ('bytecode', 'deployedBytecode')},
                  'immutableReferences': artifact['deployedBytecode'].get('immutableReferences', {})}
        report['selected_artifacts'][name] = record
        require(not any(record['linkReferences'].values()), 'library links require separate review: ' + name)
        record['raw_metadata_binding'] = helper.bind_raw_metadata(artifact, md)
        record['bytecodes'] = {k: helper.identity(bytes.fromhex(artifact[k]['object'].removeprefix('0x'))) for k in ('bytecode', 'deployedBytecode')}
        require(all(v['bytes'] for v in record['bytecodes'].values()), 'empty saved bytecode')
        for entries in record['immutableReferences'].values():
            for entry in entries:
                require(set(entry) == {'start', 'length'} and type(entry['start']) is int and type(entry['length']) is int
                        and entry['start'] >= 0 and entry['length'] > 0 and entry['start'] + entry['length'] <= record['bytecodes']['deployedBytecode']['bytes'], 'immutable range differs')
        if name in SUITES:
            tests = {}
            for value in md['output']['abi']:
                if value['type'] == 'function' and value['name'].startswith(('test', 'invariant_')):
                    signature = value['name'] + '(' + ','.join(abi_type(x) for x in value['inputs']) + ')'
                    require(signature not in tests, 'duplicate ABI test signature')
                    tests[signature] = len(value['inputs'])
            require(len(tests) == SUITES[name][1], 'metadata ABI suite count differs: ' + name)
            expected[name] = tests
    current, suites_seen, seen, summary, count = None, set(), set(), [], 0
    for line in log_lines([receipt / 'forge-test.stdout', receipt / 'forge-test.stderr'], report):
        require(not line.startswith(('[FAIL', '[SKIP')), 'actual failure/skip present')
        require('failed preprocessing' not in line.lower(), 'native preprocessor warning requires diagnosis')
        if line.startswith(('Ran ', 'Suite result:')):
            summary.append(line)
            require(len(summary) <= 256 and sum(map(len, summary)) <= 65536, 'summary bound exceeded')
        match = re.fullmatch(r'Ran (\d+) tests? for ([^:]+):(\w+)', line)
        if match:
            current = match[3]
            require(current in expected and current not in suites_seen and match[2] == SUITES[current][0]
                    and int(match[1]) == len(expected[current]), 'logged suite differs')
            suites_seen.add(current)
        elif line.startswith('[PASS]'):
            require(current in expected, 'unscoped PASS')
            matches = [signature for signature in expected[current]
                       if line.startswith('[PASS] ' + signature)
                       and (len(line) == len('[PASS] ' + signature)
                            or line[len('[PASS] ' + signature)] == ' ')]
            require(len(matches) == 1, 'PASS does not match one metadata ABI signature')
            signature = matches[0]
            require((current, signature) not in seen, 'duplicate logged signature')
            if signature.startswith('invariant_'):
                workload = re.search(r'\(runs: (\d+), calls: (\d+), reverts: (\d+)\)', line)
                require(workload and tuple(map(int, workload.groups())) == (256, 12800, 0), 'actual invariant workload differs')
            elif expected[current][signature]:
                workload = re.search(r'\(runs: (\d+),', line)
                require(workload and int(workload[1]) == 256, 'actual fuzz workload differs')
            seen.add((current, signature))
            count += 1
    require(suites_seen == set(SUITES) and seen == {(s, t) for s in expected for t in expected[s]} and count == 284, 'exact logged ABI signatures incomplete')
    require(summary == run['summary'], 'logged summary differs')
    report['verified_tests'] = {s: sorted(t) for s, t in expected.items()}
    report['compiled_metadata_source_union'] = sorted(source_union)
    report['compiled_metadata_source_union_count'] = len(source_union)
    report['build_info_graphs'] = []
    build_sources = set()
    for path in sorted((out / 'build-info').glob('*.json')):
        info = load(path, report)
        require(set(info) == {'id', 'source_id_to_path', 'language'} and info['id'] == path.stem and info['language'] == 'Solidity', 'unknown build-info shape')
        graph_sources = set(info['source_id_to_path'].values())
        require(set(info['source_id_to_path']) == {str(i) for i in range(len(graph_sources))}, 'build-info source IDs differ')
        build_sources.update(graph_sources)
        require(all(p in files and p.endswith('.sol') for p in graph_sources), 'unlisted build-info source')
        report['build_info_graphs'].append({'file': str(path), 'source_paths': sorted(graph_sources),
                                          'outside_selected_metadata_union': sorted(graph_sources - source_union)})
    if report['build_info_graphs']:
        require(source_union <= build_sources, 'selected metadata source absent from build-info')
    report['build_info_source_union_count'] = len(build_sources)
    for name, before in list(report['checked_files'].items()):
        path = Path(name)
        require(path.stat().st_size == before['bytes'] and digest(path) == before['sha256'], 'checked file changed: ' + name)
    report.update(status='broader-native-saved-receipt-and-selected-templates-consistent', pass_count=count,
                  selected_artifact_count=15, all_checked_files_unchanged_after=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--receipt-dir', type=Path, required=True)
    parser.add_argument('--helpers-root', type=Path, default=REPO, help='root containing the exact pinned published helpers')
    parser.add_argument('--manifest', type=Path, default=Path('/private/tmp/carry-full-close-candidate-integration/SOURCE_INPUTS.json'))
    parser.add_argument('--output', type=Path, required=True)
    args = parser.parse_args()
    require(not args.output.resolve().is_relative_to((args.receipt_dir / 'project').resolve()), 'output must not alter project inputs/artifacts')
    with args.output.open('x') as output:
        report = {'status': 'pending', 'checked_files': {}, 'selected_artifacts': {},
                  'scope': ['saved receipt/source/metadata/template consistency only',
                            'not installed immutable-runtime equality or executed-byte authentication',
                            'not prior-dynamic/whole-project acceptance, gas result or candidate adoption']}
        code = 0
        try:
            verify(args, report)
        except Exception as exc:
            code = 1
            report.update(status='failed', error=type(exc).__name__ + ': ' + str(exc))
        report['exit_code'] = code
        json.dump(report, output, indent=2)
        output.write('\n')
    return code


if __name__ == '__main__':
    sys.exit(main())
