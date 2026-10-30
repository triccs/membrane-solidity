#!/usr/bin/env python3
"""Parent-only single-variant diagnostic; no artifact/runtime authentication claim."""
import argparse
import fcntl
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import re
import shutil
import sys
import time
import uuid

ROOT = Path(__file__).resolve().parent
GUARD = Path('/private/tmp/carry-full-close-candidate-native-integration-20261016/run_native_integration.py')
GUARD_SHA = '07915a155e307eb47fa796264f52ee8f35d490f156832fad150eeae293a37b89'
HELPER = Path('/private/tmp/carry-maturity-symbolic-preparation-20261016/run_symbolic.py')
HELPER_SHA = '68dd3b6f654615563dc3c9c113ca6354340766ef1caf9192898e88bc6cc7a9de'
PREP_SHA = '38d846129540c5cfe5cd2c36dfb1b3e0f861b3c2694818f5fa02ad120f7a6953'
BASE = Path('/private/tmp/carry-full-close-candidate-native-integration-20261016/runs/candidate-native-integration-19ee517124fd4de39061276e3fe85ac5')
FORGE = Path('/Users/EBmic/.foundry/bin/forge')
FORGE_SHA = 'f5457831a5740157932b8324cb8fd05390941ad23ef0db092acd074f1753bd07'
CONFIGS = ('foundry.toml', 'remappings.txt', 'foundry.lock')


def sha(path):
    h = hashlib.sha256()
    with path.open('rb') as f:
        for block in iter(lambda: f.read(65536), b''):
            h.update(block)
    return h.hexdigest()


def load(path, limit=8388608):
    if path.stat().st_size > limit:
        raise ValueError('JSON exceeds bound: ' + str(path))
    return json.loads(path.read_bytes())


def module(path, expected, name):
    if sha(path) != expected:
        raise ValueError('helper pin mismatch: ' + str(path))
    sys.dont_write_bytecode = True
    spec = importlib.util.spec_from_file_location(name, path)
    result = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(result)
    return result


def verify_origins(prep):
    result = {}
    for variant in ('original', 'candidate'):
        items = prep[variant + '_files']
        if len(items) != 1287:
            raise ValueError('expected1287 inputs')
        result[variant] = {}
        for rel, item in items.items():
            if Path(rel).is_absolute() or '..' in Path(rel).parts:
                raise ValueError('unsafe relative path')
            p = Path(item['origin'])
            if any(q.is_symlink() for q in (p, *p.parents)) or not p.is_file():
                raise ValueError('nonregular/symlink origin: ' + str(p))
            if p.stat().st_size != item['bytes'] or sha(p) != item['sha256']:
                raise ValueError('origin changed: ' + str(p))
            result[variant][rel] = item['sha256']
    for key in ('baseline_manifest', 'dependency_manifest', 'baseline_receipt'):
        item = prep[key]
        if sha(Path(item['origin'])) != item['sha256']:
            raise ValueError('baseline evidence changed: ' + key)
    return result


def validate_config(default, native, diagnostic, baseline_default, baseline_native):
    if default != baseline_default or native != baseline_native:
        raise ValueError('effective configuration differs from frozen baseline (including remappings)')
    if set(default) != set(native) or {k for k in default if default[k] != native[k]} != {'dynamic_test_linking'}:
        raise ValueError('unexpected native delta')
    if default['dynamic_test_linking'] is not True or native['dynamic_test_linking'] is not False:
        raise ValueError('unexpected dynamic mode')
    expected = dict(native, extra_output=['storageLayout'])
    if diagnostic != expected:
        raise ValueError('diagnostic delta must be only extra_output storageLayout')
    return {'dynamic_test_linking': [True, False], 'extra_output': [native['extra_output'], ['storageLayout']]}


def selected_results(path, prep):
    expected = {t['name']: t for suite in prep['suites'] for t in suite['tests']}
    observed = {}
    with path.open('rb') as f:
        while True:
            raw = f.readline(65537)
            if not raw:
                break
            if len(raw) > 65536:
                raise ValueError('oversize result line')
            line = raw.decode('utf-8').rstrip('\r\n')
            if line.startswith('[PASS]'):
                match = re.match(r'\[PASS\] (\w+)\(', line)
                if not match or match[1] not in expected or match[1] in observed:
                    raise ValueError('unexpected or duplicate PASS name')
                name = match[1]
                if expected[name]['fuzz'] and not re.search(r'\(runs: 256,', line):
                    raise ValueError('fuzz workload mismatch: ' + name)
                observed[name] = line
    if set(observed) != set(expected) or len(observed) != 72:
        raise ValueError('selected72 names mismatch')
    return observed


def artifact_observations(project):
    targets = {'CuratorCarryLedger.sol': 'CuratorCarryLedger', 'CuratorRateIndex.sol': 'CuratorRateIndex',
               'CarryLens.sol': 'CarryLens', 'CuratorVaultFactory.sol': 'CuratorVaultFactory',
               'CuratorVault.sol': 'CuratorVault'}
    records = []
    for source, name in targets.items():
        path = project / 'out' / source / (name + '.json')
        artifact = load(path)
        layout = artifact.get('storageLayout')
        if not isinstance(layout, dict) or 'storage' not in layout or 'types' not in layout:
            raise ValueError('storageLayout missing: ' + name)
        raw = artifact.get('rawMetadata')
        if not isinstance(raw, str):
            raise ValueError('rawMetadata missing: ' + name)
        metadata = json.loads(raw)
        sizes = {}
        for field in ('bytecode', 'deployedBytecode'):
            value = artifact[field]['object'].removeprefix('0x')
            if len(value) % 2 or not re.fullmatch('[0-9a-fA-F]*', value):
                raise ValueError('unlinked/nonhex template: ' + name)
            sizes[field] = len(value) // 2
        records.append({'path': str(path), 'sha256': sha(path), 'bytes': path.stat().st_size,
                        'template_bytes': sizes, 'compiler': metadata.get('compiler'),
                        'settings': metadata.get('settings'), 'sources': metadata.get('sources'),
                        'immutableReferences': artifact['deployedBytecode'].get('immutableReferences'),
                        'linkReferences': {k: artifact[k].get('linkReferences') for k in ('bytecode', 'deployedBytecode')},
                        'storageLayout': layout, 'raw_metadata_sha256': hashlib.sha256(raw.encode()).hexdigest()})
    return records


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--variant', required=True, choices=('original', 'candidate'))
    parser.add_argument('--storage-layout-flag-reviewed', required=True, action='store_true',
                        help='root has independently checked Forge flag support')
    args = parser.parse_args()
    prep_path = ROOT / 'PREPARATION.json'
    if sha(prep_path) != PREP_SHA:
        raise ValueError('preparation manifest pin mismatch')
    prep = load(prep_path)
    guard = module(GUARD, GUARD_SHA, 'extra_reviewed_guard')
    helper = module(HELPER, HELPER_SHA, 'extra_reviewed_deadline')
    baseline_paths = {k: BASE / (k + '.stdout') for k in ('config-default', 'config-native')}
    baseline_pins = {k: sha(p) for k, p in baseline_paths.items()}
    # These logs are bound by the already-pinned baseline receipt phase digests.
    receipt = load(Path(prep['baseline_receipt']['origin']))
    for label, digest in baseline_pins.items():
        phase = next(p for p in receipt['phases'] if p['label'] == label)
        if phase['stdout_sha256'] != digest:
            raise ValueError('baseline config log pin mismatch')
    baselines = {k: load(p) for k, p in baseline_paths.items()}
    run = ROOT / ('runs/' + args.variant + '-' + uuid.uuid4().hex)
    run.mkdir(parents=True)
    project = run / 'project'
    report = {'phases': [], 'variant': args.variant, 'resource_abort': False, 'deadline_seconds': 600,
              'timed_out': False, 'test_execution_started': False, 'authentication_claim': False,
              'scope': 'selected regression and saved-template/layout observations; parent review required'}
    started, code = time.monotonic(), 2
    guard.snapshot = helper.SampledDeadline(guard.snapshot, started, seconds=600)
    cancellation = guard.CancellationGuard(report)
    tools = {str(GUARD): GUARD_SHA, str(HELPER): HELPER_SHA, str(FORGE): FORGE_SHA,
             str(prep_path): PREP_SHA, str(Path(__file__)): sha(Path(__file__))}
    for name, attr in [('ps', 'PS'), ('memory_pressure', 'MEMORY'), ('sysctl', 'SYSCTL')]:
        tools[str(getattr(guard, attr))] = prep['baseline_receipt']['executables_before_sha256'][name]
    with guard.GLOBAL_LOCK.open('a') as lock, cancellation:
        try:
            cancellation.install()
            helper.install_interrupt(cancellation)
            fcntl.flock(lock.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
            cancellation.check()
            overrides = [k for k in os.environ if k.startswith(('FOUNDRY_', 'DAPP_')) or k in ('SOLC_VERSION', 'SOLC_BINARY')]
            if overrides:
                raise ValueError('inherited overrides refused: ' + ','.join(sorted(overrides)))
            for path, digest in tools.items():
                if sha(Path(path)) != digest:
                    raise ValueError('tool/input identity mismatch: ' + path)
            guard.snapshot(report, prelaunch=True)
            if int(guard.probe([str(guard.SYSCTL), '-n', 'hw.memsize']).strip()) != 8589934592:
                raise ValueError('guard reviewed only for8GiB host')
            report['origins_before_sha256'] = verify_origins(prep)
            required = prep['source_bytes_' + args.variant]
            report['materialization_bytes'] = required
            report['materialization_free_bytes'] = shutil.disk_usage(guard.DATA).free
            if report['materialization_free_bytes'] - required < guard.DISK_FLOOR + 512 * 1024**2:
                raise guard.ResourceAbort('insufficient materialization plus512MiB output headroom')
            project.mkdir()
            files = prep[args.variant + '_files']
            for n, (rel, item) in enumerate(files.items()):
                cancellation.check()
                if n % 32 == 0:
                    guard.snapshot(report, prelaunch=True)
                dest = project / rel
                dest.parent.mkdir(parents=True, exist_ok=True)
                with Path(item['origin']).open('rb') as src, dest.open('xb') as out:
                    out.write(src.read())
            report['before_sha256'] = guard.inspect(project, {k:v['sha256'] for k,v in files.items()}, True)
            base_env = dict(os.environ)
            native_env = dict(base_env, FOUNDRY_DYNAMIC_TEST_LINKING='false')
            configs = {}
            for label, env, extra in [('config-default', base_env, []), ('config-native', native_env, []),
                                       ('config-diagnostic', native_env, ['--extra-output', 'storageLayout'])]:
                if guard.execute([str(FORGE), 'config', '--json', *extra], project, env, run, label, report, cancellation):
                    raise ValueError(label + ' failed')
                configs[label] = load(run / (label + '.stdout'))
            report['effective_deltas'] = validate_config(configs['config-default'], configs['config-native'],
                configs['config-diagnostic'], baselines['config-default'], baselines['config-native'])
            report['command'] = [str(FORGE), 'test', '--root', str(project), '--offline', '-j', '1',
                '--fuzz-seed', '0x5c3', '--fuzz-runs', '256', '--match-contract', prep['match_contract'],
                '--extra-output', 'storageLayout', '-vv']
            report['environment_delta'] = {'FOUNDRY_DYNAMIC_TEST_LINKING': 'false'}
            report['tool_pins'] = tools
            guard.write_json(run / 'launch.json', report)
            code = guard.execute(report['command'], project, native_env, run, 'forge-test', report, cancellation)
            report['test_process_exit_code'] = code
            parsed = guard.scan_log_paths([run/'forge-test.stdout', run/'forge-test.stderr'])
            report.update(parsed)
            if code or not parsed['log_parse_complete'] or (parsed['pass_lines'], parsed['fail_lines'], parsed['skip_lines']) != (72,0,0):
                raise ValueError('test exit/counters/log completeness mismatch')
            report['selected_results'] = selected_results(run / 'forge-test.stdout', prep)
            report['artifact_observations'] = artifact_observations(project)
            guard.snapshot(report, prelaunch=True)
            cancellation.check()
        except guard.Cancelled as exc:
            cancellation.defer()
            code = 128 + exc.signum
            report['cancelled'] = True
        except BaseException as exc:
            code = 124 if isinstance(exc, helper.SymbolicTimeout) else (86 if isinstance(exc, guard.ResourceAbort) else 2)
            report.update(error=type(exc).__name__ + ': ' + str(exc), timed_out=isinstance(exc, helper.SymbolicTimeout),
                          resource_abort=isinstance(exc, guard.ResourceAbort))
        finally:
            try:
                report['origins_after_sha256'] = verify_origins(prep)
                if project.exists():
                    report['after_sha256'] = guard.inspect(project, {k:v['sha256'] for k,v in prep[args.variant+'_files'].items()}, True)
                for path, digest in tools.items():
                    if sha(Path(path)) != digest:
                        raise ValueError('tool/preparation changed: ' + path)
                for key, path in baseline_paths.items():
                    if sha(path) != baseline_pins[key]:
                        raise ValueError('baseline config changed')
            except Exception as exc:
                report['identity_error'], code = str(exc), 2
            groups = []
            for phase in report['phases']:
                for suffix in ('stdout', 'stderr'):
                    path = run / (phase['label'] + '.' + suffix)
                    if path.exists():
                        phase[suffix+'_sha256'] = sha(path)
                if phase.get('started'):
                    try:
                        os.killpg(phase['process_group'], 0)
                    except ProcessLookupError:
                        continue
                    except OSError:
                        pass
                    groups.append(phase['process_group'])
            report['owned_groups_confirmed_gone'] = not groups
            pending = cancellation.pending if groups else cancellation.seal()
            if groups:
                report['cleanup_unresolved_groups'], code = groups, 2
            if pending is not None:
                code = 128 + pending
            report.update(exit_code=code, elapsed_seconds=time.monotonic()-started,
                          terminal_cancellation_cutoff_sealed=cancellation.sealed,
                          cancellation_signal_count=cancellation.received_count,
                          cancellation_signals=list(cancellation.received))
            guard.write_json(run / 'result.json', report)
    print(json.dumps({'result': str(run/'result.json'), 'exit_code': code}))
    return code


if __name__ == '__main__':
    sys.exit(main())
