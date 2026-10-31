#!/usr/bin/env python3
"""SYNTHETIC semantic controls: no OS process, signal, compiler or native proof."""
import argparse
import importlib.util
from pathlib import Path
import signal
import subprocess
import sys
import types
import unittest
sys.dont_write_bytecode=True
GUARD=None

class Model:
    pid=424242
    def __init__(self, null_errors=(), term_error=None, kill_error=None, poll_error=None, wait_error=None):
        self.events=[];self.now=0.;self.null_errors=iter(null_errors)
        self.term_error=term_error;self.kill_error=kill_error;self.poll_error=poll_error;self.wait_error=wait_error
        self.poll_count=0
    def monotonic(self): return self.now
    def sleep(self,seconds):
        self.events.append(('sleep',seconds));self.now=round(self.now+seconds,10)
    def killpg(self,*args,**kwargs):
        assert not kwargs
        self.events.append(('killpg',)+args)
        assert args[0]==self.pid
        if args[1]==signal.SIGTERM: exc=self.term_error
        elif args[1]==signal.SIGKILL: exc=self.kill_error
        elif args[1]==0: exc=next(self.null_errors)
        else: raise AssertionError('unexpected signal')
        if exc is not None: raise exc
    def poll(self,*args,**kwargs):
        assert not args and not kwargs
        self.events.append(('poll',));self.poll_count+=1
        if self.poll_error is not None: raise self.poll_error
        return None if self.poll_count==1 else -signal.SIGTERM
    def wait(self,*args,**kwargs):
        self.events.append(('wait',args,kwargs))
        assert args==() and kwargs=={'timeout':5}
        if self.wait_error is not None: raise self.wait_error
        return -signal.SIGKILL
    def run(self):
        original_os,original_time=GUARD.os,GUARD.time
        GUARD.os=types.SimpleNamespace(killpg=self.killpg)
        GUARD.time=types.SimpleNamespace(monotonic=self.monotonic,sleep=self.sleep)
        try: return GUARD.stop_group(self)
        finally: GUARD.os=original_os;GUARD.time=original_time

class RetryRegression(unittest.TestCase):
    def test_eperm_then_esrch_preserves_exact_original_calls(self):
        model=Model([PermissionError(1,'synthetic EPERM'),ProcessLookupError(3,'synthetic ESRCH')])
        self.assertIsNone(model.run())
        self.assertEqual(model.events,[('killpg',model.pid,signal.SIGTERM),('poll',),('killpg',model.pid,0),
            ('sleep',.1),('poll',),('killpg',model.pid,0)])
        self.assertEqual(model.poll_count,2)
        self.assertEqual(model.now,.1)

class ProbeClassControls(unittest.TestCase):
    def test_eperm_alone_cannot_return_as_absence(self):
        sentinel=KeyboardInterrupt('synthetic stop on second poll')
        model=Model([PermissionError(1,'synthetic EPERM')])
        original=model.poll
        def poll(*a,**k):
            if model.poll_count==1: model.poll_error=sentinel
            return original(*a,**k)
        model.poll=poll
        with self.assertRaises(KeyboardInterrupt) as raised: model.run()
        self.assertIs(raised.exception,sentinel)
        self.assertEqual(model.events,[('killpg',model.pid,signal.SIGTERM),('poll',),('killpg',model.pid,0),('sleep',.1),('poll',)])
    def test_initial_sigterm_permission_denial_propagates(self):
        denied=PermissionError(1,'synthetic TERM denial');model=Model(term_error=denied)
        with self.assertRaises(PermissionError) as raised: model.run()
        self.assertIs(raised.exception,denied)
        self.assertEqual(model.events,[('killpg',model.pid,signal.SIGTERM)])
    def test_persistent_eperm_uses_existing_deadline_kill_and_wait_failure(self):
        timeout=subprocess.TimeoutExpired('synthetic fixture',5)
        model=Model([PermissionError(1,'synthetic EPERM') for _ in range(50)],wait_error=timeout)
        with self.assertRaises(subprocess.TimeoutExpired) as raised: model.run()
        self.assertIs(raised.exception,timeout)
        expected=[('killpg',model.pid,signal.SIGTERM)]
        for _ in range(50): expected.extend([('poll',),('killpg',model.pid,0),('sleep',.1)])
        expected.extend([('killpg',model.pid,signal.SIGKILL),('wait',(),{'timeout':5})])
        self.assertEqual(model.events,expected);self.assertEqual(model.now,5.)
    def test_sigkill_permission_denial_still_propagates(self):
        denied=PermissionError(1,'synthetic KILL denial')
        model=Model([PermissionError(1,'synthetic EPERM') for _ in range(50)],kill_error=denied)
        with self.assertRaises(PermissionError) as raised: model.run()
        self.assertIs(raised.exception,denied)
        self.assertEqual(model.events[-1],('killpg',model.pid,signal.SIGKILL))
        self.assertFalse(any(event[0]=='wait' for event in model.events))
    def test_unrelated_poll_permission_denial_still_propagates(self):
        denied=PermissionError(1,'synthetic poll denial');model=Model(poll_error=denied)
        with self.assertRaises(PermissionError) as raised: model.run()
        self.assertIs(raised.exception,denied)
        self.assertEqual(model.events,[('killpg',model.pid,signal.SIGTERM),('poll',)])
    def test_unrelated_wait_permission_denial_still_propagates(self):
        denied=PermissionError(1,'synthetic wait denial')
        model=Model([PermissionError(1,'synthetic EPERM') for _ in range(50)],wait_error=denied)
        with self.assertRaises(PermissionError) as raised: model.run()
        self.assertIs(raised.exception,denied)
        self.assertEqual(model.events[-1],('wait',(),{'timeout':5}))
    def test_initial_esrch_keeps_early_return(self):
        model=Model(term_error=ProcessLookupError(3,'synthetic ESRCH'))
        self.assertIsNone(model.run());self.assertEqual(model.events,[('killpg',model.pid,signal.SIGTERM)])
    def test_probe_esrch_keeps_early_return(self):
        model=Model([ProcessLookupError(3,'synthetic ESRCH')])
        self.assertIsNone(model.run())
        self.assertEqual(model.events,[('killpg',model.pid,signal.SIGTERM),('poll',),('killpg',model.pid,0)])

if __name__=='__main__':
    parser=argparse.ArgumentParser(description=__doc__);parser.add_argument('--guard-path',required=True)
    args,remaining=parser.parse_known_args()
    spec=importlib.util.spec_from_file_location('review_guard',Path(args.guard_path).resolve())
    GUARD=importlib.util.module_from_spec(spec);spec.loader.exec_module(GUARD)
    unittest.main(argv=[sys.argv[0]]+remaining,verbosity=2)
