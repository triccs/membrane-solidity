"""Parent-run instrumentation of our frozen integration wrapper; no Forge calls.

Only tiny mocked probes/logs and explicitly created harmless Python sessions.
The author has NOT executed this file. Run with Python's standard library only.
"""
import argparse
from contextlib import ExitStack
import hashlib
import importlib.util
import io
import json
import os
from pathlib import Path
import signal
import subprocess
import sys
import tempfile
import time
from types import SimpleNamespace
import unittest
from unittest import mock

WRAPPER = Path(__file__).with_name('run_native_integration.py')
WRAPPER_SHA = '07915a155e307eb47fa796264f52ee8f35d490f156832fad150eeae293a37b89'
REAL_POPEN, REAL_SLEEP, REAL_TIME = subprocess.Popen, time.sleep, time.monotonic


def load_wrapper():
    raw = WRAPPER.read_bytes()
    if hashlib.sha256(raw).hexdigest() != WRAPPER_SHA:
        raise RuntimeError('wrapper changed: parent must review/re-pin instrumentation')
    spec = importlib.util.spec_from_file_location('guardrail_wrapper_under_test', WRAPPER)
    module = importlib.util.module_from_spec(spec)
    previous = sys.dont_write_bytecode
    try:
        sys.dont_write_bytecode = True
        spec.loader.exec_module(module)
    finally:
        sys.dont_write_bytecode = previous
    return module


class LineOnlyStream:
    """Reject a whole-file read and observe the explicit bounded readline size."""
    def __init__(self, raw, allowed):
        self.buffer = io.BytesIO(raw)
        self.allowed = allowed
        self.requests = []

    def readline(self, limit):
        if not 0 < limit <= self.allowed:
            raise AssertionError('unbounded line request')
        self.requests.append(limit)
        return self.buffer.readline(limit)

    def read(self, *_args):
        raise AssertionError('whole-log read is prohibited')


class WrapperGuardrailTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.w = load_wrapper()

    def resource_snapshot(self, free=None, memory=25, prelaunch=False, owned_rss=0,
                          foreign=None, owned=False):
        w = self.w
        pgid = 987654321  # Synthetic inventory identifier, never sent a signal.
        rows = f'{os.getpid()} {os.getpgrp()} 1024 /synthetic/python\n'
        if owned or owned_rss:
            self.assertEqual(owned_rss % 1024, 0)
            rows += f'999991 {pgid} {owned_rss // 1024} /synthetic/solc\n'
        if foreign:
            rows += f'999992 {pgid + 1} 1 /synthetic/{foreign}\n'
        def fake_probe(command):
            if command[0] == str(w.PS):
                return rows
            if command[0] == str(w.MEMORY):
                return f'System-wide memory free percentage: {memory}%\n'
            raise AssertionError('unexpected external probe')
        report = {}
        with mock.patch.object(w, 'probe', side_effect=fake_probe), \
             mock.patch.object(w.shutil, 'disk_usage', return_value=SimpleNamespace(
                 free=w.DISK_FLOOR if free is None else free)):
            w.snapshot(report, prelaunch=prelaunch, pgid=pgid)
        return report

    def test_disk_exact_boundary(self):
        for delta, allowed in ((-1, False), (0, True), (1, True)):
            with self.subTest(delta=delta):
                if allowed:
                    report = self.resource_snapshot(free=self.w.DISK_FLOOR + delta)
                    self.assertEqual(report['minimum_free_bytes'], self.w.DISK_FLOOR + delta)
                else:
                    with self.assertRaisesRegex(self.w.ResourceAbort, 'Data free bytes'):
                        self.resource_snapshot(free=self.w.DISK_FLOOR + delta)

    def test_memory_prelaunch_and_live_boundaries(self):
        for prelaunch, floor in ((True, 25), (False, 15)):
            for value in (floor - 1, floor, floor + 1):
                with self.subTest(prelaunch=prelaunch, value=value):
                    if value < floor:
                        with self.assertRaisesRegex(self.w.ResourceAbort, 'memory free percentage'):
                            self.resource_snapshot(memory=value, prelaunch=prelaunch)
                    else:
                        self.assertEqual(self.resource_snapshot(memory=value, prelaunch=prelaunch)
                                         ['minimum_memory_free_percent'], value)

    def test_owned_rss_boundary_and_competing_processes(self):
        for delta in (-1024, 0, 1024):  # ps RSS is quantized to KiB.
            with self.subTest(rss_delta=delta):
                if delta > 0:
                    with self.assertRaisesRegex(self.w.ResourceAbort, 'RSS exceeds 2 GiB'):
                        self.resource_snapshot(owned_rss=self.w.RSS_LIMIT + delta)
                else:
                    self.assertEqual(self.resource_snapshot(owned_rss=self.w.RSS_LIMIT + delta)
                                     ['peak_process_group_rss_bytes'], self.w.RSS_LIMIT + delta)
        for executable in ('forge', 'solc', 'solc-0.8.28', 'solc_v0.8.28', 'anvil'):
            with self.subTest(executable=executable), self.assertRaisesRegex(self.w.ResourceAbort, 'competing'):
                self.resource_snapshot(foreign=executable)
        self.resource_snapshot(owned=True)  # The owned live solc group is allowed.
        with self.assertRaisesRegex(self.w.ResourceAbort, 'competing'):
            self.resource_snapshot(owned=True, prelaunch=True)

    def test_missing_malformed_probes_refuse(self):
        w = self.w
        for text in ('', 'free 99%', 'System-wide memory free percentage: 101%',
                     'System-wide memory free percentage: 25%\nSystem-wide memory free percentage: 25%'):
            with self.subTest(text=text), self.assertRaises(w.ResourceAbort):
                w.parse_memory(text)
        for text in ('', 'bad row', '999999 999999 1 /synthetic/python'):
            with self.subTest(text=text), self.assertRaises(w.ResourceAbort):
                w.parse_processes(text)
        for exc in (FileNotFoundError('synthetic missing tool'), subprocess.TimeoutExpired('synthetic', 3)):
            with self.subTest(exc=type(exc).__name__), mock.patch.object(w.subprocess, 'run', side_effect=exc), \
                 self.assertRaisesRegex(w.ResourceAbort, 'resource probe failed'):
                w.probe(['/synthetic/never-run'])
        with mock.patch.object(w, 'probe', side_effect=w.ResourceAbort('synthetic missing probe')), \
             self.assertRaisesRegex(w.ResourceAbort, 'missing probe'):
            w.snapshot({})
        rows = f'{os.getpid()} {os.getpgrp()} 1 /synthetic/python\n'
        with mock.patch.object(w, 'probe', side_effect=[rows, 'System-wide memory free percentage: 25%']), \
             mock.patch.object(w.shutil, 'disk_usage', side_effect=OSError('synthetic')), \
             self.assertRaisesRegex(w.ResourceAbort, 'Data monitor unavailable'):
            w.snapshot({})

    def test_bounded_streaming_counts_utf8_and_summaries(self):
        raw = ('Compiling 37 files\n[PASS] café()\nRan 1 test for unit\n'
               'Suite result: ok\nfailed preprocessing\n').encode()
        stream = LineOnlyStream(raw, 129)
        result = self.w.scan_log_streams([stream, io.BytesIO(b'[FAIL: synthetic] bad()\n[SKIP] skip()\n')],
                                         max_line_bytes=128)
        self.assertTrue(result['log_parse_complete'])
        self.assertEqual((result['pass_lines'], result['fail_lines'], result['skip_lines']), (1, 1, 1))
        self.assertEqual(result['summary'], ['Ran 1 test for unit', 'Suite result: ok'])
        self.assertEqual(result['compilation_file_counts'], [37])
        self.assertTrue(result['preprocessor_warning_observed'])
        self.assertTrue(stream.requests and set(stream.requests) == {129})
        invalid = self.w.scan_log_streams([io.BytesIO(b'[PASS] first()\n\xff\n[PASS] unseen()\n')])
        self.assertFalse(invalid['log_parse_complete'])
        self.assertFalse(invalid['log_parse_bound_exceeded'])
        self.assertTrue(invalid['counts_are_partial'])
        self.assertEqual(invalid['pass_lines'], 1)

    def test_line_total_and_summary_limits_are_exact_and_partial(self):
        w = self.w
        self.assertTrue(w.scan_log_streams([io.BytesIO(b'x' * 10)], max_line_bytes=10)['log_parse_complete'])
        self.assertFalse(w.scan_log_streams([io.BytesIO(b'x' * 11)], max_line_bytes=10)['log_parse_complete'])
        exact = b'abcd\nefgh\n'  # Ten bytes, no large allocation.
        self.assertTrue(w.scan_log_streams([io.BytesIO(exact)], max_total_bytes=10)['log_parse_complete'])
        self.assertFalse(w.scan_log_streams([io.BytesIO(exact + b'z')], max_total_bytes=10)['log_parse_complete'])
        self.assertTrue(w.scan_log_streams([io.BytesIO(b'Ran x\n')], max_summary_lines=1,
                                         max_summary_bytes=6)['log_parse_complete'])
        for kwargs, raw in (({'max_summary_lines': 1}, b'Ran x\nRan y\n'),
                            ({'max_summary_bytes': 5}, b'Ran x\n')):
            result = w.scan_log_streams([io.BytesIO(raw)], **kwargs)
            self.assertFalse(result['log_parse_complete'])
            self.assertTrue(result['log_parse_bound_exceeded'])
            self.assertTrue(result['counts_are_partial'])
            self.assertLessEqual(len(result['summary']), 1)
        for limit in ('max_line_bytes', 'max_total_bytes', 'max_summary_lines', 'max_summary_bytes'):
            with self.subTest(limit=limit), self.assertRaises(ValueError):
                w.scan_log_streams([], **{limit: 0})
        self.assertTrue(w.scan_log_streams([io.BytesIO(b'Compiling 1 files\n' * 256)])['log_parse_complete'])
        self.assertFalse(w.scan_log_streams([io.BytesIO(b'Compiling 1 files\n' * 257)])['log_parse_complete'])

    def test_real_parent_term_hup_are_record_only_until_check(self):
        w = self.w
        previous = {sig: signal.getsignal(sig) for sig in (signal.SIGTERM, signal.SIGHUP)}
        with w.CancellationGuard({}) as guard:
            guard.install()
            for sig in (signal.SIGTERM, signal.SIGHUP):
                os.kill(os.getpid(), sig)  # This test process only, with guard installed.
            self.assertEqual(guard.pending, signal.SIGTERM)
            self.assertEqual(guard.received_count, 2)
            guard.defer()
            guard.check()  # Deferred handler never raises asynchronously.
            guard.resume(check=False)
            with self.assertRaises(w.Cancelled):
                guard.check()
        self.assertEqual({sig: signal.getsignal(sig) for sig in previous}, previous)

    def run_cancelled_child(self, signum, assignment_race=False, ignore_term=False, repeated=False):
        """Only an explicitly created harmless Python child session is signaled."""
        w = self.w
        report = {'phases': []}
        guard = w.CancellationGuard(report)
        captured = []
        with tempfile.TemporaryDirectory(prefix='carry-wrapper-child-test-') as tmp:
            root = Path(tmp)
            ready = root / 'ready'
            code = 'import signal,time\nfrom pathlib import Path\n'
            if ignore_term:
                code += 'signal.signal(signal.SIGTERM, signal.SIG_IGN)\n'
            code += f'Path({str(ready)!r}).write_text("ready")\ntime.sleep(30)\n'
            command = [sys.executable, '-u', '-c', code]
            def factory(*args, **kwargs):
                self.assertTrue(kwargs['start_new_session'])
                proc = REAL_POPEN(*args, **kwargs)
                captured.append(proc)
                self.assertEqual(os.getpgid(proc.pid), proc.pid)
                self.assertNotEqual(proc.pid, os.getpgrp())
                deadline = REAL_TIME() + 3
                while not ready.exists() and proc.poll() is None and REAL_TIME() < deadline:
                    REAL_SLEEP(.01)
                self.assertTrue(ready.exists(), 'harmless child did not become ready')
                if assignment_race:
                    self.assertEqual(guard.depth, 1)
                    guard.handle(signum, None)  # After spawn, before caller assigns proc.
                return proc
            def fake_snapshot(_report, prelaunch=False, pgid=None):
                if not prelaunch and not assignment_race:
                    self.assertEqual(pgid, captured[0].pid)
                    guard.handle(signum, None)
                return []
            original_stop = w.stop_group
            def accelerated_repeated_cleanup(proc):
                self.assertIs(proc, captured[0])
                self.assertGreater(guard.depth, 0)
                ticks = iter(range(100))
                def cleanup_sleep(_seconds):
                    for sig in (signal.SIGTERM, signal.SIGHUP):
                        guard.handle(sig, None)
                    REAL_SLEEP(.005)
                with mock.patch.object(w.time, 'monotonic', side_effect=lambda: next(ticks)), \
                     mock.patch.object(w.time, 'sleep', side_effect=cleanup_sleep):
                    original_stop(proc)
            try:
                with ExitStack() as stack:
                    stack.enter_context(mock.patch.object(w.subprocess, 'Popen', side_effect=factory))
                    stack.enter_context(mock.patch.object(w, 'snapshot', side_effect=fake_snapshot))
                    if repeated:
                        stack.enter_context(mock.patch.object(w, 'stop_group', side_effect=accelerated_repeated_cleanup))
                    with self.assertRaises(w.Cancelled) as caught:
                        w.execute(command, root, dict(os.environ), root, 'synthetic-child', report, guard)
                    self.assertEqual(caught.exception.signum, signum)
                self.assertEqual(len(captured), 1)
                proc = captured[0]
                self.assertIsNotNone(proc.poll())
                with self.assertRaises(ProcessLookupError):
                    os.killpg(proc.pid, 0)
                phase = report['phases'][0]
                self.assertTrue(phase['started'] and phase['owned_group_cleanup_requested'])
                self.assertEqual(phase['interrupted_by'], 'Cancelled')
                self.assertEqual(guard.pending, signum)
                if repeated:
                    self.assertEqual(proc.returncode, -signal.SIGKILL)
                    self.assertGreater(guard.received_count, 2)
                    self.assertLessEqual(len(guard.received), 8)
            finally:
                for proc in captured:
                    # Bound cleanup even if an assertion fails. Only our recorded session.
                    if proc.poll() is None:
                        try:
                            os.killpg(proc.pid, signal.SIGKILL)
                        except ProcessLookupError:
                            pass
                    proc.wait(timeout=3)

    def test_owned_sleeping_group_term_and_hup_cleanup(self):
        for signum in (signal.SIGTERM, signal.SIGHUP):
            with self.subTest(signum=signum):
                self.run_cancelled_child(signum)

    def test_term_ignoring_child_repeated_cancellation_still_kills_owned_group(self):
        self.run_cancelled_child(signal.SIGTERM, ignore_term=True, repeated=True)

    def test_cancellation_between_popen_return_and_handle_assignment(self):
        self.run_cancelled_child(signal.SIGHUP, assignment_race=True)

    def test_pending_cancellation_before_popen_never_spawns(self):
        w = self.w
        guard = w.CancellationGuard({})
        def cancelled_preflight(_report, **_kwargs):
            guard.handle(signal.SIGTERM, None)
            return []
        with tempfile.TemporaryDirectory() as tmp, mock.patch.object(w, 'snapshot', side_effect=cancelled_preflight), \
             mock.patch.object(w.subprocess, 'Popen') as popen, self.assertRaises(w.Cancelled):
            w.execute(['/synthetic/not-launched'], Path(tmp), {}, Path(tmp), 'never', {'phases': []}, guard)
        popen.assert_not_called()

    def test_seal_freezes_first_signal_and_ignores_late_handlers(self):
        w = self.w
        before = w.CancellationGuard({})
        before.handle(signal.SIGHUP, None)
        self.assertEqual(before.seal(), signal.SIGHUP)
        before.handle(signal.SIGTERM, None)
        self.assertEqual((before.pending, before.frozen_pending, before.received_count),
                         (signal.SIGHUP, signal.SIGHUP, 1))
        after = w.CancellationGuard({})
        self.assertIsNone(after.seal())
        for sig in (signal.SIGTERM, signal.SIGHUP):
            after.handle(sig, None)
        self.assertEqual((after.pending, after.frozen_pending, after.received_count, after.received),
                         (None, None, 0, []))
        after.check()

    def test_actual_main_refusal_receipt_preseal_nonzero_postseal_ignored(self):
        w = self.w
        base_guard = w.CancellationGuard
        for timing in ('before', 'after'):
            class AtSeal(base_guard):
                def seal(self):
                    if timing == 'before':
                        self.handle(signal.SIGTERM, None)
                    result = super().seal()
                    if timing == 'after':
                        self.handle(signal.SIGTERM, None)
                    return result
            with self.subTest(timing=timing), tempfile.TemporaryDirectory(prefix='carry-wrapper-cutoff-') as tmp:
                root = Path(tmp)
                with ExitStack() as stack:
                    stack.enter_context(mock.patch.object(w, 'ROOT', root))
                    stack.enter_context(mock.patch.object(w, 'GLOBAL_LOCK', root / 'lock'))
                    stack.enter_context(mock.patch.object(w, 'CancellationGuard', AtSeal))
                    stack.enter_context(mock.patch.object(w, 'snapshot', side_effect=w.ResourceAbort('synthetic preflight refusal')))
                    stack.enter_context(mock.patch.object(w, 'digest', return_value='0' * 64))
                    stack.enter_context(mock.patch.object(sys, 'argv', [str(WRAPPER)]))
                    stack.enter_context(mock.patch.dict(os.environ, {}, clear=True))
                    stack.enter_context(mock.patch('builtins.print'))
                    stack.enter_context(mock.patch.object(w.subprocess, 'Popen') )
                    result = w.main()
                receipts = list((root / 'runs').glob('*/result.json'))
                self.assertEqual(len(receipts), 1)
                report = json.loads(receipts[0].read_text())
                self.assertFalse(report['test_execution_started'])
                self.assertTrue(report['owned_groups_confirmed_gone'])
                self.assertTrue(report['terminal_cancellation_cutoff_sealed'])
                self.assertEqual(result, 128 + signal.SIGTERM if timing == 'before' else 86)
                self.assertEqual(report.get('cancelled', False), timing == 'before')
                self.assertEqual(report['cancellation_signal_count'], 1 if timing == 'before' else 0)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--wrapper', type=Path, default=WRAPPER)
    args, unittest_args = parser.parse_known_args()
    WRAPPER = args.wrapper.resolve()
    unittest.main(argv=[sys.argv[0], *unittest_args])
