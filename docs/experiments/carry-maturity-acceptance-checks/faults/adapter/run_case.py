#!/usr/bin/env python3
"""Parent-only: one fresh native case; no aggregate mutation-rate claim."""
import argparse
import fcntl
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import re
import sys
import time

ROOT = Path(__file__).resolve().parent
LEDGER = 'contracts/vaults/CuratorCarryLedger.sol'
TEST = 'test/CarryFullCloseMaturityEquivalence.t.sol'
GUARD_SHA = '07915a155e307eb47fa796264f52ee8f35d490f156832fad150eeae293a37b89'
HELPER_SHA = '68dd3b6f654615563dc3c9c113ca6354340766ef1caf9192898e88bc6cc7a9de'


def sha(path):
    h = hashlib.sha256()
    with path.open('rb') as source:
        for part in iter(lambda: source.read(65536), b''):
            h.update(part)
    return h.hexdigest()


def imported(path, name):
    spec = importlib.util.spec_from_file_location(name, path)
    value = importlib.util.module_from_spec(spec)
    sys.dont_write_bytecode = True
    spec.loader.exec_module(value)
    return value


def expected_reason(control):
    # Numeric formatting may include Foundry's bracketed scientific annotation.
    def n(value):
        return str(value) + r'(?: \[[^\]]+\])?'
    i = control[:3]
    if i in ('F01', 'F02'):
        return r'assertion failed: ' + n(700) + ' != ' + n(0)
    if i == 'F03':
        return 'assertion failed: 0x' + ('0' * 63 + '1' + '0' * 128) + ' != 0x' + '0' * 192
    if i == 'F04':
        return r'assertion failed: ' + n(1036900) + ' != ' + n(100)
    if i == 'F05':
        return r'assertion failed: ' + n(2) + ' != ' + n(1)
    if i == 'F06':
        return r'lot array pruned: ' + n(0) + ' != ' + n(1)
    raise ValueError('unknown control')


def classify(run, control, exit_code, expected_names, guard):
    parsed = guard.scan_log_paths([run / 'forge.stdout', run / 'forge.stderr'])
    if not parsed['log_parse_complete']:
        return {'classification': 'inconclusive', 'bounded_parse': parsed}
    records, compiled, active = {}, False, False
    for path in (run / 'forge.stdout', run / 'forge.stderr'):
        with path.open('rb') as stream:
            while raw := stream.readline(65537):
                if len(raw) > 65536:
                    raise RuntimeError('classification line bound exceeded')
                line = raw.decode().rstrip('\r\n')
                compiled |= line == 'Compiler run successful!'
                if line.startswith('Ran 8 tests for '):
                    if not line.endswith('test/CarryFullCloseMaturityEquivalence.t.sol:CarryFullCloseMaturityEquivalenceTest'):
                        raise RuntimeError('unexpected selected suite')
                    active = True
                elif line.startswith('Suite result:'):
                    active = False
                elif active:
                    fail = re.match(r'^\[FAIL: (.*)\] (test\w+)\(', line)
                    good = re.match(r'^\[PASS\] (test\w+)\(', line)
                    if fail or good:
                        name = fail[2] if fail else good[1]
                        if name in records or name not in expected_names or len(records) >= 8:
                            raise RuntimeError('duplicate/unexpected selected outcome')
                        records[name] = {'status': 'fail' if fail else 'pass', 'reason': fail[1] if fail else None}
    complete = parsed['log_parse_complete'] and compiled and set(records) == expected_names and len(records) == 8
    if not complete:
        status = 'inconclusive'
    elif control is None:
        status = 'positive-pass' if exit_code == 0 and all(x['status'] == 'pass' for x in records.values()) else 'positive-failed'
    else:
        observed = records[control['expected_detector']]
        detected = exit_code == 1 and observed['status'] == 'fail' and re.fullmatch(expected_reason(control['id']), observed['reason']) is not None
        status = 'expected-assertion-observed' if detected else ('survived' if exit_code == 0 else 'inconclusive')
    return {'classification': status, 'compiled_successfully': compiled, 'outcomes': records, 'bounded_parse': parsed,
            'detector_reason_regex': expected_reason(control['id']) if control else None,
            'scope': 'named assertion observation; other failures require parent review; not campaign kill-rate'}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('case')
    args = parser.parse_args()
    pins_raw = (ROOT / 'PINS.json').read_bytes()
    pins = json.loads(pins_raw)
    def check_tools():
        if (ROOT / 'PINS.json').read_bytes() != pins_raw:
            raise RuntimeError('pins changed')
        for k, item in pins.items():
            path = Path(item['path'])
            if str(path.resolve()) != item['resolved_path'] or sha(path) != item['sha256']:
                raise RuntimeError('pinned file changed: ' + k)
    check_tools()
    if pins['guard']['sha256'] != GUARD_SHA or pins['helper']['sha256'] != HELPER_SHA:
        raise RuntimeError('guard/helper pin differs')
    guard = imported(pins['guard']['path'], 'frozen_fault_guard')
    helper = imported(pins['helper']['path'], 'reviewed_deadline_helper')
    preparation = json.loads(Path(pins['preparation']['path']).read_text())
    controls = {c['id']: c for c in json.loads(Path(pins['controls']['path']).read_text())}
    if args.case not in ('original-positive', 'candidate-positive', *controls):
        parser.error('case must be original-positive, candidate-positive or exact F01..F06 id from controls')
    control = controls.get(args.case)
    variant = 'original' if args.case == 'original-positive' else 'candidate'
    manifest = json.loads(Path(pins['manifest']['path']).read_text())[variant]
    if len(manifest) != 40:
        raise RuntimeError('expected 40 frozen inputs')
    source = Path(preparation['frozen_fixture_root']) / variant
    expected = {rel: item['sha256'] for rel, item in manifest.items()}
    guard.inspect(source, expected)
    run = ROOT / args.case
    run.mkdir()  # Exclusive: never overwrite a prior case.
    project = run / 'project'
    report = {'case': args.case, 'variant': variant, 'phases': [], 'resource_abort': False, 'timed_out': False,
              'classification': 'inconclusive', 'deadline_seconds': 600, 'runner_sha256': sha(Path(__file__)),
              'preparation_pins_sha256': hashlib.sha256(pins_raw).hexdigest(), 'source_before_sha256': dict(expected)}
    started, code = time.monotonic(), 2
    guard.snapshot = helper.SampledDeadline(guard.snapshot, started)
    cancellation = guard.CancellationGuard(report)
    with guard.GLOBAL_LOCK.open('a') as lock, cancellation:
        try:
            cancellation.install()
            helper.install_interrupt(cancellation)
            fcntl.flock(lock.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
            cancellation.check()
            if any(k.startswith(('FOUNDRY_', 'DAPP_')) for k in os.environ):
                raise RuntimeError('inherited Foundry/Dapp overrides refused')
            guard.snapshot(report, prelaunch=True)
            if int(guard.probe([str(guard.SYSCTL), '-n', 'hw.memsize']).strip()) != 8589934592:
                raise RuntimeError('guard reviewed for 8-GiB host only')
            if control:
                for baseline in ('original-positive', 'candidate-positive'):
                    result = json.loads((ROOT / baseline / 'result.json').read_text())
                    if result['classification'] != 'positive-pass' or result['exit_code'] != 0 or result['runner_sha256'] != report['runner_sha256'] or result['preparation_pins_sha256'] != report['preparation_pins_sha256']:
                        raise RuntimeError('contemporaneous positive baseline absent/different')
            for rel in expected:
                cancellation.check()
                target = project / rel
                target.parent.mkdir(parents=True, exist_ok=True)
                with (source / rel).open('rb') as src, target.open('xb') as dst:
                    for block in iter(lambda: src.read(65536), b''):
                        dst.write(block)
                if os.stat(source / rel).st_ino == os.stat(target).st_ino:
                    raise RuntimeError('copied input shares inode')
                guard.snapshot(report, prelaunch=True)
            guard.inspect(project, expected, exact_inventory=True)
            if control:
                target = project / LEDGER
                text = target.read_text()
                if sha(target) != control['baseline_ledger_sha256'] or text.count(control['before']) != 1:
                    raise RuntimeError('fault baseline/substitution differs')
                target.write_text(text.replace(control['before'], control['after'], 1))
                expected[LEDGER] = control['faulted_ledger_sha256']
            report['project_before_sha256'] = guard.inspect(project, expected, exact_inventory=True)
            names = set(re.findall(r'function (test\w+)\(', (project / TEST).read_text()))
            env = dict(os.environ, FOUNDRY_DYNAMIC_TEST_LINKING='false')
            command = [pins['forge']['path'], 'test', '--root', str(project), '--offline', '-j', '1', '--fuzz-seed', '0x5c3',
                       '--fuzz-runs', '256', '--match-contract', '^CarryFullCloseMaturityEquivalenceTest$', '-vv']
            report.update(command=command, foundry_overrides={'FOUNDRY_DYNAMIC_TEST_LINKING': 'false'}, control=control)
            guard.write_json(run / 'launch.json', report)
            observed = guard.execute(command, project, env, run, 'forge', report, cancellation)
            report['forge_exit_code'] = observed
            report.update(classify(run, control, observed, names, guard))
            guard.snapshot(report, prelaunch=True)
            code = 0 if report['classification'] in ('positive-pass', 'expected-assertion-observed') else 1
        except guard.Cancelled as exc:
            code = 128 + exc.signum
            report['error'] = str(exc)
        except BaseException as exc:
            code, fields = helper.failure_result(exc, guard)
            report.update(fields, classification='inconclusive', error=type(exc).__name__ + ': ' + str(exc))
        finally:
            try:
                report['project_after_sha256'] = guard.inspect(project, expected, exact_inventory=True)
                report['source_after_sha256'] = guard.inspect(source, {r: i['sha256'] for r, i in manifest.items()})
                check_tools()
            except Exception as exc:
                report['identity_error'], code, report['classification'] = str(exc), 2, 'inconclusive'
            groups = []
            for phase in report['phases']:
                for suffix in ('stdout', 'stderr'):
                    p = run / (phase['label'] + '.' + suffix)
                    if p.exists():
                        phase[suffix + '_sha256'] = sha(p)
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
            if groups or pending is not None:
                code, report['classification'] = (128 + pending if pending is not None else 2), 'inconclusive'
            report.update(exit_code=code, terminal_cancellation_cutoff_sealed=cancellation.sealed,
                          cancellation_signal_count=cancellation.received_count, cancellation_signals=list(cancellation.received),
                          elapsed_seconds=time.monotonic() - started)
            guard.write_json(run / 'result.json', report)
    print(json.dumps({'result': str(run / 'result.json'), 'exit_code': code}))
    return code


if __name__ == '__main__':
    sys.exit(main())
