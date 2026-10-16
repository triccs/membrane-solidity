#!/usr/bin/env python3
"""Parent-run local adapter controls; no Node/Java/Forge or model execution."""
import importlib.util
import os
from pathlib import Path
import signal
import sys
import unittest

sys.dont_write_bytecode = True
ROOT = Path(__file__).resolve().parent


def load(path, name):
    spec = importlib.util.spec_from_file_location(name, path)
    value = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(value)
    return value


adapter = load(ROOT / 'run_symbolic.py', 'symbolic_adapter_controls')
guard_path = Path('/private/tmp/carry-full-close-candidate-native-integration-20261016/run_native_integration.py')
if adapter.sha(guard_path) != adapter.GUARD_SHA:
    raise RuntimeError('reviewed guard pin differs')
guard = load(guard_path, 'symbolic_control_guard')


class SymbolicControls(unittest.TestCase):
    def test_actual_self_sigint_records_then_checkpoint_raises_and_restores(self):
        previous = signal.getsignal(signal.SIGINT)
        cancellation = guard.CancellationGuard({})
        with cancellation:
            cancellation.install()
            adapter.install_interrupt(cancellation)
            self.assertEqual(cancellation.previous[signal.SIGINT], previous)
            os.kill(os.getpid(), signal.SIGINT)
            # Reaching here demonstrates no asynchronous KeyboardInterrupt/Cancelled.
            self.assertEqual(cancellation.pending, signal.SIGINT)
            self.assertEqual(cancellation.received_count, 1)
            with self.assertRaises(guard.Cancelled) as caught:
                cancellation.check()
            self.assertEqual(caught.exception.signum, signal.SIGINT)
        self.assertEqual(signal.getsignal(signal.SIGINT), previous)

    def test_expired_deadline_refuses_snapshot(self):
        calls = []
        deadline = adapter.SampledDeadline(lambda *_a, **_k: calls.append(True), 0, clock=lambda: 600)
        with self.assertRaises(adapter.SymbolicTimeout):
            deadline({})
        self.assertEqual(calls, [])

    def test_deadline_checks_after_probe(self):
        ticks = iter((599, 601))
        calls = []
        deadline = adapter.SampledDeadline(lambda *_a, **_k: calls.append(True), 0, clock=lambda: next(ticks))
        with self.assertRaises(adapter.SymbolicTimeout):
            deadline({})
        self.assertEqual(calls, [True])

    def test_unexpired_deadline_preserves_snapshot_result(self):
        deadline = adapter.SampledDeadline(lambda *_a, **_k: ['row'], 0, clock=lambda: 599)
        self.assertEqual(deadline({}, prelaunch=True), ['row'])

    def test_timeout_is_nonzero_inconclusive_not_resource_or_invariant_result(self):
        code, fields = adapter.failure_result(adapter.SymbolicTimeout('expired'), guard)
        self.assertEqual(code, 124)
        self.assertEqual(fields, {'timed_out': True, 'symbolic_outcome': 'inconclusive', 'resource_abort': False})
        code, fields = adapter.failure_result(guard.ResourceAbort('floor'), guard)
        self.assertEqual(code, 86)
        self.assertFalse(fields['timed_out'])
        self.assertTrue(fields['resource_abort'])


if __name__ == '__main__':
    unittest.main()
