#!/usr/bin/env python3
"""Parent-run TS controls, raw outcomes require parent log review."""
import fcntl
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import sys
import time
import uuid

ROOT = Path(__file__).resolve().parent
COMMANDS = ROOT / 'CONTROL_COMMANDS.json'
COMMANDS_SHA = '4345a99eb63acab294df03ef34f0a460a6861691ce397304e7952287939e099f'
TOOLS = {
    'guard': ('/private/tmp/carry-full-close-candidate-native-integration-20261016/run_native_integration.py',
              '07915a155e307eb47fa796264f52ee8f35d490f156832fad150eeae293a37b89'),
    'helper': ('/private/tmp/carry-maturity-symbolic-preparation-20261016/run_symbolic.py',
               '68dd3b6f654615563dc3c9c113ca6354340766ef1caf9192898e88bc6cc7a9de'),
    'node': ('/opt/homebrew/Cellar/node/23.5.0/bin/node',
             '9ccbdefcb644e0dff1872ee9ceb54dcadd26b78df6a3c23f04155d301047bcb1'),
    'cli': ('/opt/homebrew/lib/node_modules/@informalsystems/quint/dist/src/cli.js',
            'ac12595b1cb7253feec93c79417615c6eb20fc3b6a3df35c5e3530b24e90a501'),
}


def digest(path):
    value = hashlib.sha256()
    with path.open('rb') as source:
        for block in iter(lambda: source.read(65536), b''):
            value.update(block)
    return value.hexdigest()


def imported(path, name):
    spec = importlib.util.spec_from_file_location(name, path)
    value = importlib.util.module_from_spec(spec)
    sys.dont_write_bytecode = True
    spec.loader.exec_module(value)
    return value


def main():
    if digest(COMMANDS) != COMMANDS_SHA:
        raise RuntimeError('reviewed command manifest differs')
    manifest = json.loads(COMMANDS.read_text())
    pins = {path: item['sha256'] for path, item in manifest['pins'].items()}
    pins.update({path: pin for path, pin in TOOLS.values()})
    pins[str(COMMANDS)] = COMMANDS_SHA
    pins[str(Path(__file__).resolve())] = digest(Path(__file__))
    def checked():
        actual = {path: digest(Path(path)) for path in pins}
        if actual != pins:
            raise RuntimeError('selected input/tool bytes changed')
        return actual
    before = checked()
    guard = imported(TOOLS['guard'][0], 'frozen_model_control_guard')
    helper = imported(TOOLS['helper'][0], 'reviewed_model_deadline')
    run = ROOT / ('controls-' + uuid.uuid4().hex)
    run.mkdir()
    report = {'phases': [], 'input_tool_before_sha256': before, 'resource_abort': False,
              'timed_out': False, 'deadline_seconds': 600, 'parent_log_review_required': True,
              'acceptance_claim': False, 'scope': 'TS transformation controls, not symbolic/EVM execution',
              'selected_tool_pins_not_full_node_dependency_closure': True}
    started, code = time.monotonic(), 2
    guard.snapshot = helper.SampledDeadline(guard.snapshot, started)
    cancellation = guard.CancellationGuard(report)
    staged = {}
    with guard.GLOBAL_LOCK.open('a') as lock, cancellation:
        try:
            cancellation.install()
            helper.install_interrupt(cancellation)
            fcntl.flock(lock.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
            overrides = [k for k in os.environ if k.startswith(('FOUNDRY_', 'DAPP_')) or k in
                         ('NODE_OPTIONS', 'QUINT_HOME', 'NODE_PATH')]
            if overrides:
                raise RuntimeError('inherited overrides refused: ' + ', '.join(sorted(overrides)))
            cancellation.check()
            guard.snapshot(report, prelaunch=True)
            if int(guard.probe([str(guard.SYSCTL), '-n', 'hw.memsize']).strip()) != 8589934592:
                raise RuntimeError('guard reviewed only for 8-GiB host')
            env = {'HOME': '/Users/EBmic', 'PATH': '/usr/bin:/bin',
                   'NODE_OPTIONS': '--max-old-space-size=128'}
            report['environment'] = env
            jobs = [('helper-controls', manifest['controls_command'], 0)]
            jobs += [('positive-' + str(i), cmd, 0) for i, cmd in enumerate(manifest['positive_commands'])]
            negative = manifest['negative_staging']
            for i, model in enumerate(negative['model_sources']):
                directory = run / ('negative-' + str(i))
                directory.mkdir()
                for source, name in ((model, 'carry_full_close_maturity.qnt'),
                                     (negative['negative_source'], 'carry_full_close_maturity_negative.qnt')):
                    destination = directory / name
                    with Path(source).open('rb') as src, destination.open('xb') as dst:
                        for block in iter(lambda: src.read(65536), b''):
                            dst.write(block)
                    if digest(destination) != pins[source] or os.stat(source).st_ino == destination.stat().st_ino:
                        raise RuntimeError('negative stage bytes/inode differ')
                    staged[str(destination)] = pins[source]
                    cancellation.check()
                    guard.snapshot(report, prelaunch=True)
                for name in negative['names']:
                    command = [part.replace('<exclusive-stage>', str(directory)).replace('<exact-name>', name)
                               for part in negative['command_template']]
                    jobs.append(('negative-' + str(i) + '-' + name, command, 1))
            report.update(staged_before_sha256=dict(staged), expected_phase_count=13)
            guard.write_json(run / 'launch.json', report)
            if len(jobs) != 13:
                raise RuntimeError('expected thirteen phases')
            for label, command, expected in jobs:
                cancellation.check()
                checked()
                if command[0] != '/opt/homebrew/bin/quint' or '--backend=typescript' not in command:
                    raise RuntimeError('unexpected manifest command/backend')
                argv = [TOOLS['node'][0], TOOLS['cli'][0], *command[1:]]
                observed = guard.execute(argv, ROOT, env, run, label, report, cancellation)
                report['phases'][-1].update(expected_exit_code=expected, expected_exit_matched=observed == expected,
                                           outcome_requires_parent_log_review=True)
                if observed != expected:
                    raise RuntimeError('unexpected phase exit: ' + label)
            guard.snapshot(report, prelaunch=True)
            code = 0
            report['all_thirteen_expected_exits_observed'] = True
        except guard.Cancelled as exc:
            code = 128 + exc.signum
            report['error'] = str(exc)
        except BaseException as exc:
            code, fields = helper.failure_result(exc, guard)
            report.update(fields, error=type(exc).__name__ + ': ' + str(exc))
        finally:
            try:
                report['input_tool_after_sha256'] = checked()
                report['staged_after_sha256'] = {p: digest(Path(p)) for p in staged}
                if report['staged_after_sha256'] != staged:
                    raise RuntimeError('negative stage changed')
            except Exception as exc:
                report['identity_error'], code = str(exc), 2
            groups = []
            for phase in report['phases']:
                for suffix in ('stdout', 'stderr'):
                    path = run / (phase['label'] + '.' + suffix)
                    if path.exists():
                        phase[suffix + '_sha256'] = digest(path)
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
                code = 128 + pending if pending is not None else 2
            report.update(exit_code=code, terminal_cancellation_cutoff_sealed=cancellation.sealed,
                          cancellation_signal_count=cancellation.received_count,
                          cancellation_signals=list(cancellation.received), elapsed_seconds=time.monotonic() - started)
            guard.write_json(run / 'result.json', report)
    print(json.dumps({'result': str(run / 'result.json'), 'exit_code': code}))
    return code


if __name__ == '__main__':
    sys.exit(main())
