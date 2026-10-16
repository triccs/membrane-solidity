#!/usr/bin/env python3
"""Parent-only single symbolic attempt; imports the reviewed resource guard."""
import fcntl
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import signal
import socket
import sys
import time
import uuid

ROOT = Path(__file__).resolve().parent
PINS = ROOT / 'PINNED_INPUTS.json'
GUARD_SHA = '07915a155e307eb47fa796264f52ee8f35d490f156832fad150eeae293a37b89'


def sha(path):
    h = hashlib.sha256()
    with path.open('rb') as stream:
        for block in iter(lambda: stream.read(65536), b''):
            h.update(block)
    return h.hexdigest()


class SymbolicTimeout(RuntimeError):
    pass


class SampledDeadline:
    def __init__(self, snapshot, started, seconds=600, clock=time.monotonic):
        self.snapshot, self.started, self.seconds, self.clock = snapshot, started, seconds, clock

    def check(self):
        if self.clock() - self.started >= self.seconds:
            raise SymbolicTimeout('sampled 600-second execution deadline exceeded')

    def __call__(self, *args, **kwargs):
        self.check()
        result = self.snapshot(*args, **kwargs)
        self.check()
        return result


def install_interrupt(cancellation):
    cancellation.previous[signal.SIGINT] = signal.getsignal(signal.SIGINT)
    signal.signal(signal.SIGINT, cancellation.handle)


def failure_result(exc, guard):
    if isinstance(exc, SymbolicTimeout):
        return 124, {'timed_out': True, 'symbolic_outcome': 'inconclusive', 'resource_abort': False}
    return (86 if isinstance(exc, guard.ResourceAbort) else 2), {
        'timed_out': False, 'symbolic_outcome': 'execution-error',
        'resource_abort': isinstance(exc, guard.ResourceAbort)}


def main():
    pins_raw = PINS.read_bytes()
    pins = json.loads(pins_raw)
    def verify_pins():
        if PINS.read_bytes() != pins_raw:
            raise RuntimeError('input manifest changed')
        for name, item in pins.items():
            path = Path(item['path'])
            if str(path.resolve()) != item['resolved_path'] or path.stat().st_size != item['bytes'] or sha(path) != item['sha256']:
                raise RuntimeError('pinned input changed: ' + name)
        return {k: v['sha256'] for k, v in pins.items()}
    before = verify_pins()
    if before['guard'] != GUARD_SHA:
        raise RuntimeError('reviewed guard pin differs')
    spec = importlib.util.spec_from_file_location('reviewed_native_guard', pins['guard']['path'])
    guard = importlib.util.module_from_spec(spec)
    sys.dont_write_bytecode = True
    spec.loader.exec_module(guard)
    run = ROOT / ('run-' + uuid.uuid4().hex)
    run.mkdir()
    report = {'phases': [], 'before_sha256': before, 'resource_abort': False,
              'scope': 'depth-three bounded model attempt only; no EVM/formal adoption claim',
              'command': None, 'parent_log_review_required': True, 'input_manifest_sha256': hashlib.sha256(pins_raw).hexdigest(),
              'runner_sha256': sha(Path(__file__))}
    started, code = time.monotonic(), 2
    resource_snapshot = guard.snapshot
    def recording_snapshot(report, *args, **kwargs):
        rows = resource_snapshot(report, *args, **kwargs)
        pgid = kwargs.get('pgid')
        if pgid is not None:
            report['last_successful_owned_group_snapshot'] = {
                'pgid': pgid, 'monotonic': time.monotonic(),
                'rows': [row for row in rows if row['pgid'] == pgid],
                'resource_probes_passed': True}
        return rows
    guard.snapshot = SampledDeadline(recording_snapshot, started)
    report.update(deadline_seconds=600, timed_out=False, symbolic_outcome='not-classified')
    cancellation = guard.CancellationGuard(report)
    with guard.GLOBAL_LOCK.open('a') as lock, cancellation:
        try:
            cancellation.install()
            install_interrupt(cancellation)
            fcntl.flock(lock.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
            cancellation.check()
            overrides = [k for k in os.environ if k.startswith(('FOUNDRY_', 'DAPP_')) or k in
                         ('NODE_OPTIONS', 'QUINT_HOME', 'APALACHE_JAR', 'JVM_ARGS', 'JVM_GC_ARGS',
                          'JAVA_TOOL_OPTIONS', 'JDK_JAVA_OPTIONS', '_JAVA_OPTIONS')]
            if overrides:
                raise RuntimeError('inherited overrides refused: ' + ', '.join(sorted(overrides)))
            rows = guard.snapshot(report, prelaunch=True)
            if any(Path(row['executable']).name in ('java', 'apalache-mc', 'quint') for row in rows):
                raise RuntimeError('visible competing Java/Apalache/Quint process')
            if int(guard.probe([str(guard.SYSCTL), '-n', 'hw.memsize']).strip()) != 8589934592:
                raise RuntimeError('guard reviewed only for 8-GiB host')
            # Bind an ephemeral localhost port to exclude an existing server at selection.
            # The close-to-launch race is disclosed; no remote endpoint is accepted.
            with socket.socket() as reservation:
                reservation.bind(('127.0.0.1', 0))
                port = reservation.getsockname()[1]
            (run / 'tmp').mkdir()
            env = {'HOME': '/Users/EBmic', 'PATH': '/opt/homebrew/opt/openjdk@17/bin:/usr/bin:/bin',
                   'QUINT_HOME': '/Users/EBmic/.quint', 'APALACHE_JAR': pins['apalache_jar']['path'],
                   'JVM_ARGS': '-Xmx1024m', 'JVM_GC_ARGS': '-XX:+UseG1GC',
                   'NODE_OPTIONS': '--max-old-space-size=128', 'TMPDIR': str(run / 'tmp')}
            command = [pins['node']['path'], '--require', pins['deny_download']['path'], pins['quint_cli']['path'],
                       'verify', pins['model']['path'], '--backend=apalache', '--apalache-version=0.56.1',
                       '--server-endpoint=127.0.0.1:' + str(port), '--main=carry_full_close_maturity',
                       '--max-steps=3', '--invariant=safety']
            report.update(command=command, environment=env, endpoint_race_qualification=True)
            guard.write_json(run / 'launch.json', report)
            cancellation.check()
            code = guard.execute(command, run, env, run, 'quint-verify', report, cancellation)
        except guard.Cancelled as exc:
            code = 128 + exc.signum
            report['error'] = str(exc)
        except BaseException as exc:
            code, fields = failure_result(exc, guard)
            report.update(fields, error=type(exc).__name__ + ': ' + str(exc))
        finally:
            try:
                report['after_sha256'] = verify_pins()
            except Exception as exc:
                report['identity_error'] = str(exc)
                code = 2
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
            report['underlying_node_exit_code'] = (report['phases'][0].get('exit_code')
                                                    if report['phases'] else None)
            pending = cancellation.pending if groups else cancellation.seal()
            if groups:
                report['cleanup_unresolved_groups'], code = groups, 2
            if pending is not None:
                code = 128 + pending
            report.update(exit_code=code, terminal_cancellation_cutoff_sealed=cancellation.sealed,
                          cancellation_signal_count=cancellation.received_count,
                          cancellation_signals=list(cancellation.received), elapsed_seconds=time.monotonic() - started)
            guard.write_json(run / 'result.json', report)
    print(json.dumps({'result': str(run / 'result.json'), 'exit_code': code}))
    return code


if __name__ == '__main__':
    sys.exit(main())
