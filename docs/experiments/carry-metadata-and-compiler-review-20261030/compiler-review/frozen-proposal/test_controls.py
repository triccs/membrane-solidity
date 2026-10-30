#!/usr/bin/env python3
"""Synthetic controls only. Every launched child is Python fake output/sleep code."""
import contextlib
import json
import os
from pathlib import Path
import signal
import subprocess
import sys
import tempfile
import time
import unittest
from unittest import mock
sys.dont_write_bytecode=True
sys.path.insert(0,str(Path(__file__).resolve().parent))
import run_pair as r
from keccak import keccak256
REAL_GROUP_LIVENESS='--real-group-liveness' in sys.argv
if REAL_GROUP_LIVENESS:sys.argv.remove('--real-group-liveness')

class Controls(unittest.TestCase):
    def setUp(self):
        r.ACCEPTED_RECEIPT=False
        self.temp=tempfile.TemporaryDirectory(prefix='carry-fresh-fake-',dir='/private/tmp')
        self.path=Path(self.temp.name); self.input=self.path/'input.json';self.input.write_text('{}')
        self.launched=[];self.real_popen=subprocess.Popen;self.real_killpg=os.killpg;self.real_probe=r.monitor.probe
        self.memory=50;self.rss=1024;self.rss_override=None;self.foreign=False
        self.diskmock=mock.patch.object(r.shutil,'disk_usage',return_value=type('Disk',(),{'free':10*1024**3})())
        self.diskmock.start()
        self.probe=mock.patch.object(r.monitor,'probe',side_effect=self.fake_probe);self.probe.start()
        self.popen=mock.patch.object(r.subprocess,'Popen',side_effect=self.fake_popen);self.popen.start()
        # Fake fixtures launch no descendants. Their leader is the complete group.
        # Deterministic liveness avoids sandbox EPERM after a just-reaped fake PID.
        # This is a synthetic oracle, not a test of real-host process inventory.
        self.killpg=None
        if not REAL_GROUP_LIVENESS:
            self.killpg=mock.patch.object(os,'killpg',side_effect=self.fake_killpg);self.killpg.start()
    def tearDown(self):
        self.popen.stop();self.probe.stop();self.diskmock.stop()
        for child in self.launched:
            if child.poll() is None:r.monitor.stop_group(child)
        if self.killpg:self.killpg.stop()
        self.temp.cleanup()
    def fake_popen(self,*args,**kwargs):
        self.assertEqual(args[0][0],sys.executable,'only fake Python subprocesses allowed')
        child=self.real_popen(*args,**kwargs);self.launched.append(child);return child
    def fake_killpg(self,pgid,sig):
        known=[proc for proc in self.launched if proc.pid==pgid]
        if known and known[0].poll() is not None:raise ProcessLookupError()
        if known and sig==0:return None
        return self.real_killpg(pgid,sig)
    def actual_rows(self):
        # The pinned real probe uses subprocess.run internally. Restore its real
        # Popen for this exact ps command; never route observation through fake tools.
        with mock.patch.object(r.subprocess,'Popen',self.real_popen):
            output=self.real_probe([str(r.monitor.PS),'-axo','pid=,pgid=,rss=,comm='])
        return r.monitor.parse_processes(output)
    def fake_probe(self,command):
        if str(r.monitor.MEMORY) in command:return 'System-wide memory free percentage: '+str(self.memory)+'%\n'
        if str(r.monitor.PS) in command:
            if REAL_GROUP_LIVENESS:
                groups={proc.pid for proc in self.launched}
                selected=[row for row in self.actual_rows() if row['pid']==os.getpid() or row['pgid'] in groups]
                rows=[]
                for row in selected:
                    rss=self.rss_override if row['pgid'] in groups and self.rss_override is not None else row['rss_bytes']//1024
                    rows.append(f"{row['pid']} {row['pgid']} {rss} {row['executable']}")
                if self.foreign:rows.append('999999 999999 1 solc-0.8.28')
                return '\n'.join(rows)
            rows=[f'{os.getpid()} {os.getpgrp()} 100 python']
            for proc in self.launched:
                proc.poll()
                try:os.killpg(proc.pid,0)
                except ProcessLookupError:continue
                rows.append(f'{proc.pid} {proc.pid} {self.rss} python-fake')
            if self.foreign:rows.append('999999 999999 1 solc-0.8.28')
            return '\n'.join(rows)
        raise AssertionError('unexpected probe')
    def run_fake(self,body,seconds=5):
        report={'phases':[]};c=r.monitor.CancellationGuard(report);c.install();r.helper.install_interrupt(c)
        try:
            phase=r.execute_one([sys.executable,'-c',body],self.input,self.path,'fake',report,c,time.monotonic()+seconds)
            return phase,report
        finally:c.restore()
    def gone(self):
        if REAL_GROUP_LIVENESS:
            for child in self.launched:self.assertIsNotNone(child.poll())
            groups={proc.pid for proc in self.launched}
            self.assertFalse(any(row['pgid'] in groups for row in self.actual_rows()))
            return
        for child in self.launched:
            self.assertIsNotNone(child.poll())
            with self.assertRaises(ProcessLookupError):os.killpg(child.pid,0)
    def test_keccak_known_answers_and_rate_boundary(self):
        self.assertEqual(keccak256(b''),'c5d2460186f7233c927e7db2dcc703c0e500b653ca82273b7bfad8045d85a470')
        self.assertEqual(keccak256(b'abc'),'4e03657aea45a94fc7d47ba826c8d667c0d1e6e33a64a036ec44f58fa12d6c45')
        # Fixed Keccak-256 known answer for 135 ASCII a bytes (padding byte 0x81).
        self.assertEqual(keccak256(b'a'*135),'34367dc248bbd832f4e3e69dfaac2f92638bd0bbd18f2912ba4ef454919cf446')
    def test_bounded_success_stdin_and_sanitized_environment(self):
        body="import json,os,sys; print(json.dumps({'stdin':sys.stdin.read(),'env':sorted(os.environ)}))"
        phase,_=self.run_fake(body);out=json.loads((self.path/'fake.stdout').read_text())
        self.assertEqual(out['stdin'],'{}');self.assertNotIn('LD_PRELOAD',out['env'])
        self.assertTrue(phase['owned_group_gone']);self.assertEqual(phase['exit_code'],0);self.gone()
    def test_stdout_cap_stops_and_cleans(self):
        with mock.patch.object(r,'STDOUT_CAP',1024):
            with self.assertRaisesRegex(RuntimeError,'stdout byte cap'):self.run_fake("import os,time;os.write(1,b'x'*4096);time.sleep(10)")
        self.assertLessEqual((self.path/'fake.stdout').stat().st_size,1024);self.gone()
    def test_stderr_cap_stops_and_cleans(self):
        with mock.patch.object(r,'STDERR_CAP',1024):
            with self.assertRaisesRegex(RuntimeError,'stderr byte cap'):self.run_fake("import os,time;os.write(2,b'x'*4096);time.sleep(10)")
        self.gone()
    def test_both_pipes_above_os_buffer_drained(self):
        phase,_=self.run_fake("import os;os.write(1,b'a'*262144);os.write(2,b'b'*262144)")
        self.assertEqual(phase['stdout_bytes'],262144);self.assertEqual(phase['stderr_bytes'],262144);self.gone()
    def test_aggregate_cap_stops_and_cleans(self):
        with mock.patch.object(r,'package_bytes',return_value=r.TOTAL_CAP):
            with self.assertRaisesRegex(RuntimeError,'aggregate byte cap'):self.run_fake("import os,time;os.write(1,b'x');time.sleep(10)")
        self.gone()
    def test_quiet_tmpdir_growth_sampled_and_cleans(self):
        body="import os,time;from pathlib import Path;Path(os.environ['TMPDIR'],'quiet.tmp').write_bytes(b'x'*2048);time.sleep(10)"
        with mock.patch.object(r,'ROOT',self.path),mock.patch.object(r,'TOTAL_CAP',1024):
            with self.assertRaisesRegex(RuntimeError,'sampled aggregate package/TMPDIR'):
                self.run_fake(body)
        self.assertEqual((self.path/'quiet.tmp').stat().st_size,2048);self.gone()
    def test_authenticated_import_refuses_tamper(self):
        with self.assertRaisesRegex(RuntimeError,'SHA mismatch'):
            r.authenticated_module('fake','keccak.py','0'*64)
    def test_total_deadline_stops_and_cleans(self):
        with self.assertRaisesRegex(RuntimeError,'wall deadline'):self.run_fake('import time;time.sleep(10)',.1)
        self.gone()
    def test_prelaunch_memory_floor_no_launch(self):
        self.memory=24
        with self.assertRaises(r.monitor.ResourceAbort):self.run_fake('pass')
        self.assertEqual(self.launched,[])
    def test_live_memory_floor_cleans(self):
        real=self.fake_popen
        def low(*a,**k):
            child=real(*a,**k);self.memory=14;return child
        with mock.patch.object(r.subprocess,'Popen',side_effect=low):
            with self.assertRaises(r.monitor.ResourceAbort):self.run_fake('import time;time.sleep(10)')
        self.gone()
    def test_group_rss_floor_cleans(self):
        self.rss=2*1024**2+1
        self.rss_override=self.rss
        with self.assertRaisesRegex(r.monitor.ResourceAbort,'RSS'):self.run_fake('import time;time.sleep(10)')
        self.gone()
    @unittest.skipUnless(REAL_GROUP_LIVENESS,'real-ps descendant visibility is parent-only actual-OS control')
    def test_dead_leader_descendant_visible_to_real_group_inventory(self):
        pidfile=self.path/'descendant.pid'
        body=("import os,time;from pathlib import Path\n"
              "child=os.fork()\n"
              "if child==0:\n time.sleep(5);os._exit(0)\n"
              "Path("+repr(str(pidfile))+").write_text(str(child));os._exit(0)\n")
        leader=self.fake_popen([sys.executable,'-c',body],start_new_session=True,
            stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL)
        try:
            self.assertEqual(leader.wait(timeout=3),0)
            child_pid=int(r.read(pidfile,128))
            members=[row for row in self.actual_rows() if row['pgid']==leader.pid]
            self.assertTrue(any(row['pid']==child_pid for row in members))
            with self.assertRaisesRegex(RuntimeError,'owned group remains'):r.group_gone(leader)
        finally:
            # Separate fixture cleanup for the exact known PGID. This deliberately
            # does NOT assert that pinned monitor.stop_group handles a dead leader.
            self.real_killpg(leader.pid,signal.SIGTERM)
            cutoff=time.monotonic()+2
            while any(row['pgid']==leader.pid for row in self.actual_rows()) and time.monotonic()<cutoff:
                time.sleep(.05)
            if any(row['pgid']==leader.pid for row in self.actual_rows()):
                self.real_killpg(leader.pid,signal.SIGKILL)
                cutoff=time.monotonic()+2
                while any(row['pgid']==leader.pid for row in self.actual_rows()) and time.monotonic()<cutoff:
                    time.sleep(.05)
            self.assertFalse(any(row['pgid']==leader.pid for row in self.actual_rows()))
    def test_foreign_compiler_refuses_before_launch(self):
        self.foreign=True
        with self.assertRaisesRegex(r.monitor.ResourceAbort,'competing'):self.run_fake('pass')
        self.assertEqual(self.launched,[])
    def test_disk_two_gib_floor_is_stronger_than_monitor(self):
        with mock.patch.object(r.shutil,'disk_usage',return_value=type('Disk',(),{'free':1800*1024**2})()):
            with self.assertRaisesRegex(RuntimeError,'2 GiB'):self.run_fake('pass')
        self.assertEqual(self.launched,[])
    def test_signal_cancellation_cleans(self):
        with self.assertRaises(r.monitor.Cancelled):self.run_fake('import os,signal,time;os.kill(os.getppid(),signal.SIGTERM);time.sleep(10)')
        self.gone()
    def test_sigint_cleans(self):
        with self.assertRaises(r.monitor.Cancelled):self.run_fake('import os,signal,time;os.kill(os.getppid(),signal.SIGINT);time.sleep(10)')
        self.gone()
    def test_nonzero_exit_recorded(self):
        phase,_=self.run_fake('import sys;sys.exit(7)');self.assertEqual(phase['exit_code'],7);self.gone()
    def test_unparseable_monitor_refuses(self):
        with mock.patch.object(r.monitor,'probe',return_value='nonsense'):
            with self.assertRaises(r.monitor.ResourceAbort):self.run_fake('pass')
        self.assertEqual(self.launched,[])
    def test_duplicate_json_refused(self):
        with self.assertRaisesRegex(RuntimeError,'duplicate'):r.parse('{"x":1,"x":2}')
    def test_non_json_numeric_constants_rejected(self):
        for text in ('NaN','Infinity','-Infinity'):
            with self.subTest(text=text),self.assertRaisesRegex(RuntimeError,'invalid JSON number'):
                r.parse('{"value":'+text+'}')
    def test_overflow_float_rejected(self):
        for text in ('1e999','-1e999'):
            with self.subTest(text=text),self.assertRaisesRegex(RuntimeError,'invalid JSON number'):
                r.parse('{"value":'+text+'}')
    def test_numeric_value_error_controlled(self):
        previous=sys.get_int_max_str_digits();sys.set_int_max_str_digits(640)
        try:
            with self.assertRaisesRegex(RuntimeError,'invalid JSON number'):
                r.parse('{"value":'+'1'*1000+'}')
        finally:sys.set_int_max_str_digits(previous)
    def test_json_error_prague_refused(self):
        p=self.path/'out';p.write_text(json.dumps({'errors':[{'severity':'error','message':'Invalid EVM version requested.'}]}))
        with self.assertRaisesRegex(RuntimeError,'compiler rejected input'):r.validate_output(p,self.input)
    def test_incomplete_original_refuses(self):
        p=self.path/'out';p.write_text('{}');self.input.write_text(json.dumps({'sources':{'x':{'content':'x'}}}))
        with self.assertRaisesRegex(RuntimeError,'source ASTs'):r.validate_output(p,self.input)
    def fixture_output(self):
        settings={'optimizer':{'enabled':True,'runs':200},'metadata':{'bytecodeHash':'ipfs'},
            'evmVersion':'prague','viaIR':True,'libraries':{},'remappings':[],'outputSelection':{}}
        sources={key:{'content':'contract '+name+' {}\n'} for key,name in r.TARGETS.items()}
        inp={'sources':sources,'settings':settings};out={'sources':{},'contracts':{}}
        for i,(key,name) in enumerate(r.TARGETS.items()):
            content=sources[key]['content'];out['sources'][key]={'id':i,'ast':{'nodeType':'SourceUnit','id':i+100,
                'absolutePath':key,'src':f'0:{len(content.encode())}:{i}','nodes':[]}}
            meta_settings={k:v for k,v in settings.items() if k!='outputSelection'}
            meta_settings['compilationTarget']={key:name}
            metadata={'compiler':{'version':'0.8.28+commit.7893614a'},'settings':meta_settings,'output':{'abi':[]},
                'sources':{key:{'keccak256':'0x'+keccak256(content.encode())}}}
            evm={field:{'object':'0000','sourceMap':f'0:1:{i}:-:0','linkReferences':{}} for field in ('bytecode','deployedBytecode')}
            evm['deployedBytecode']['immutableReferences']={};evm['methodIdentifiers']={}
            out['contracts'][key]={name:{'abi':[],'metadata':json.dumps(metadata),'storageLayout':{'storage':[],'types':{}},
                'ir':'object "fake" {}','irOptimized':'object "fake" {}','evm':evm}}
        return inp,out
    def test_complete_fake_output_parser_positive(self):
        inp,out=self.fixture_output();self.input.write_text(json.dumps(inp));p=self.path/'output';p.write_text(json.dumps(out))
        result=r.validate_output(p,self.input);self.assertEqual(result['source_count'],2)
        self.assertEqual(set(result['targets']),set(r.TARGETS.values()))
    def test_metadata_source_tamper_refused(self):
        inp,out=self.fixture_output();inp['sources'][r.LEDGER]['content']+='x';self.input.write_text(json.dumps(inp))
        # Match AST span so the metadata binding, rather than byte span, is the failing boundary.
        out['sources'][r.LEDGER]['ast']['src']='0:'+str(len(inp['sources'][r.LEDGER]['content']))+':0'
        p=self.path/'output';p.write_text(json.dumps(out))
        with self.assertRaisesRegex(RuntimeError,'keccak mismatch'):r.validate_output(p,self.input)
    def test_missing_ir_field_refused(self):
        inp,out=self.fixture_output();out['contracts'][r.LEDGER]['CuratorCarryLedger'].pop('irOptimized')
        self.input.write_text(json.dumps(inp));p=self.path/'output';p.write_text(json.dumps(out))
        with self.assertRaisesRegex(RuntimeError,'missing expected output'):r.validate_output(p,self.input)
    def test_incomplete_original_never_launches_candidate(self):
        report={'phases':[]};c=r.monitor.CancellationGuard(report)
        with mock.patch.object(r,'verify',return_value={}),mock.patch.object(r,'execute_one',return_value={'exit_code':0}) as launch, mock.patch.object(r,'validate_output',side_effect=RuntimeError('incomplete original')):
            with self.assertRaisesRegex(RuntimeError,'incomplete original'):
                r.compile_pair({'compiler':'FAKE-NOT-LAUNCHED'},'fake',self.path,report,c,time.monotonic()+5)
        self.assertEqual(launch.call_count,1);self.assertEqual(launch.call_args.args[3],'original')
    def test_reference_bounds_refused(self):
        with self.assertRaisesRegex(RuntimeError,'outside'):r.references_complete({'id':[{'start':1,'length':5}]},4)
    def test_incomplete_source_map_refused(self):
        with self.assertRaisesRegex(RuntimeError,'source map'):r.source_map_complete('0:1:0:BAD')
    def test_global_lock_contention(self):
        import fcntl
        lock=self.path/'lock'
        with lock.open('w') as a,lock.open('r') as b:
            fcntl.flock(a,fcntl.LOCK_EX|fcntl.LOCK_NB)
            with self.assertRaises(BlockingIOError):fcntl.flock(b,fcntl.LOCK_EX|fcntl.LOCK_NB)
    def test_saved_mismatch_refutes_hypotheses(self):
        saved={'bytecode':{'object':'0x00'},'deployedBytecode':{'object':'0x00'}}
        p=self.path/'saved';p.write_text(json.dumps(saved));relative=str(p)
        plan={'saved_artifacts':{label:{'ledger_artifact':relative,'facet_artifact':relative} for label in ('original','candidate')}}
        results={label:{'targets':{name:{'objects':{field:{'object':'ab','template_bytes':1} for field in ('bytecode','deployedBytecode')}} for name in r.TARGETS.values()}} for label in ('original','candidate')}
        comparison=r.compare_saved(results,plan)
        self.assertEqual(comparison['fresh_pair_complete'],'PASS')
        self.assertEqual(comparison['exact_saved_object_match'],'REFUTED')
        self.assertEqual(comparison['facet_runtime_plus_598'],'REFUTED')
    def terminal_fixture(self):
        hypotheses={key:'PASS' for key in r.HYPOTHESIS_KEYS}
        report={'status':'PENDING_TERMINAL_AUTHENTICATION','phases':[{'started':True,'process_group':999999,'owned_group_gone':True}],
            'hypotheses':dict(hypotheses),'comparison_observations':{'saved_object_equalities':{'raw_equal':True},'template_byte_deltas':{'facet':598}}}
        return report,r.monitor.CancellationGuard(report),hypotheses
    def assert_invalidated(self,report,status='INCONCLUSIVE'):
        self.assertEqual(report['status'],status)
        self.assertEqual(set(report['hypotheses'].values()),{'INCONCLUSIVE'})
        self.assertTrue(report['comparison_observations']['saved_object_equalities']['raw_equal'])
    def terminal(self,report,cancellation,hypotheses):
        with mock.patch.object(r,'verify',return_value={}),mock.patch.object(r,'verify_all_groups'):
            deadline=time.monotonic()+5
            ready=r.finalize_terminal(report,'fake',cancellation,deadline,hypotheses)
            return r.publish_result(self.path,report,'fake',cancellation,deadline,ready)
    def test_terminal_success_authenticates_hypotheses(self):
        report,c,hyp=self.terminal_fixture();self.terminal(report,c,hyp)
        self.assertEqual(report['status'],'COMPLETE_FRESH_PAIR');self.assertEqual(report['hypotheses'],hyp)
    def test_terminal_refuted_hypothesis_remains_valid_complete_evidence(self):
        report,c,hyp=self.terminal_fixture();hyp['exact_saved_object_match']='REFUTED';hyp['facet_runtime_plus_598']='REFUTED'
        self.terminal(report,c,hyp)
        self.assertEqual(report['status'],'COMPLETE_FRESH_PAIR');self.assertEqual(report['hypotheses'],hyp)
    def test_post_comparison_pin_drift_invalidates_pass(self):
        report,c,hyp=self.terminal_fixture()
        with mock.patch.object(r,'verify',side_effect=RuntimeError('post-comparison pin drift')),mock.patch.object(r,'verify_all_groups'):
            r.finalize_terminal(report,'fake',c,time.monotonic()+5,hyp)
        self.assert_invalidated(report);self.assertFalse(report['post_pins_verified'])
    def test_terminal_group_failure_invalidates_pass(self):
        report,c,hyp=self.terminal_fixture()
        with mock.patch.object(r,'verify',return_value={}),mock.patch.object(r,'verify_all_groups',side_effect=RuntimeError('owned group remains')):
            r.finalize_terminal(report,'fake',c,time.monotonic()+5,hyp)
        self.assert_invalidated(report);self.assertFalse(report['cancellation_sealed'])
    def test_terminal_seal_failure_invalidates_pass(self):
        report,c,hyp=self.terminal_fixture()
        with mock.patch.object(c,'seal',side_effect=RuntimeError('seal failed')):self.terminal(report,c,hyp)
        self.assert_invalidated(report)
    def test_terminal_cancellation_invalidates_pass(self):
        report,c,hyp=self.terminal_fixture();c.handle(signal.SIGTERM,None);self.terminal(report,c,hyp)
        self.assert_invalidated(report,'CANCELLED')
    def test_preexisting_cancellation_cannot_become_complete(self):
        report,c,hyp=self.terminal_fixture();report['status']='CANCELLED';self.terminal(report,c,hyp)
        self.assert_invalidated(report,'CANCELLED')
    def test_comparison_crossing_deadline_keeps_only_raw_observations(self):
        report,c,hyp=self.terminal_fixture();now=[0.0]
        comparison=dict(hyp,saved_object_equalities={'raw_equal':True},template_byte_deltas={'facet':598})
        def late_comparison(*args):now[0]=2.0;return comparison
        with mock.patch.object(r.time,'monotonic',side_effect=lambda:now[0]),mock.patch.object(r,'compare_saved',side_effect=late_comparison):
            with self.assertRaisesRegex(RuntimeError,'wall deadline'):
                r.compare_pair({}, {},report,c,1.0)
        self.assertTrue(report['comparison_observations']['saved_object_equalities']['raw_equal'])
    def test_post_pin_validation_crossing_deadline_cannot_complete(self):
        report,c,hyp=self.terminal_fixture();now=[0.0]
        def late_verify(*args):now[0]=2.0;return {}
        with mock.patch.object(r.time,'monotonic',side_effect=lambda:now[0]),mock.patch.object(r,'verify',side_effect=late_verify),mock.patch.object(r,'verify_all_groups'):
            r.finalize_terminal(report,'fake',c,1.0,hyp)
        self.assert_invalidated(report)
    def test_seal_crossing_deadline_cannot_complete(self):
        report,c,hyp=self.terminal_fixture();now=[0.0];real_seal=c.seal
        def late_seal():
            result=real_seal();now[0]=2.0;return result
        with mock.patch.object(r.time,'monotonic',side_effect=lambda:now[0]),mock.patch.object(r,'verify',return_value={}),mock.patch.object(r,'verify_all_groups'),mock.patch.object(c,'seal',side_effect=late_seal):
            ready=r.finalize_terminal(report,'fake',c,1.0,hyp)
            self.assertFalse(r.publish_result(self.path,report,'fake',c,1.0,ready))
        self.assert_invalidated(report)
    def assert_no_accepted_pass(self,report):
        self.assert_invalidated(report)
        self.assertFalse(r.ACCEPTED_RECEIPT)
        self.assertFalse((self.path/'RESULT.pending.json').exists())
        if (self.path/'RESULT.json').exists():
            persisted=r.parse((self.path/'RESULT.json').read_bytes())
            self.assertEqual(persisted['status'],'INCONCLUSIVE')
            self.assertNotIn('PASS',persisted['hypotheses'].values())
    def publication_fixture(self):
        report,c,hyp=self.terminal_fixture()
        with mock.patch.object(r,'verify',return_value={}),mock.patch.object(r,'verify_all_groups'):
            ready=r.finalize_terminal(report,'fake',c,time.monotonic()+5,hyp)
        return report,c,ready
    def test_delayed_receipt_serialization_cannot_publish_pass(self):
        report,c,ready=self.publication_fixture();now=[0.0];encode=r.receipt_bytes
        def delayed(record):
            data=encode(record);now[0]=2.0;return data
        with mock.patch.object(r.time,'monotonic',side_effect=lambda:now[0]),mock.patch.object(r,'receipt_bytes',side_effect=delayed),mock.patch.object(r,'verify',return_value={}),mock.patch.object(r,'verify_all_groups'):
            self.assertFalse(r.publish_result(self.path,report,'fake',c,1.0,ready))
        self.assert_no_accepted_pass(report)
    def test_delayed_pending_write_cannot_publish_pass(self):
        report,c,ready=self.publication_fixture();now=[0.0];write=r.bounded_write
        def delayed(path,data,cap):
            write(path,data,cap)
            if path.name=='RESULT.pending.json':now[0]=2.0
        with mock.patch.object(r.time,'monotonic',side_effect=lambda:now[0]),mock.patch.object(r,'bounded_write',side_effect=delayed),mock.patch.object(r,'verify',return_value={}),mock.patch.object(r,'verify_all_groups'):
            self.assertFalse(r.publish_result(self.path,report,'fake',c,1.0,ready))
        self.assert_no_accepted_pass(report)
    def test_postwrite_disk_failure_cannot_leave_accepted_pass(self):
        report,c,ready=self.publication_fixture();calls=[0]
        def postwrite_failure():
            calls[0]+=1
            if calls[0]==2:raise RuntimeError('postwrite free-space floor failure')
        with mock.patch.object(r,'disk_check',side_effect=postwrite_failure),mock.patch.object(r,'verify',return_value={}),mock.patch.object(r,'verify_all_groups'):
            self.assertFalse(r.publish_result(self.path,report,'fake',c,time.monotonic()+5,ready))
        self.assert_no_accepted_pass(report)
    def test_atomic_rename_failure_invalidates_pending_pass(self):
        report,c,ready=self.publication_fixture()
        with mock.patch.object(r,'verify',return_value={}),mock.patch.object(r,'verify_all_groups'),mock.patch.object(r.os,'replace',side_effect=OSError('synthetic rename failure')):
            self.assertFalse(r.publish_result(self.path,report,'fake',c,time.monotonic()+5,ready))
        self.assert_no_accepted_pass(report)
    def test_cancellation_during_serialization_cannot_publish_pass(self):
        report,c,ready=self.publication_fixture();encode=r.receipt_bytes
        def cancelled(record):
            c.handle(signal.SIGTERM,None);return encode(record)
        with mock.patch.object(r,'receipt_bytes',side_effect=cancelled),mock.patch.object(r,'verify',return_value={}),mock.patch.object(r,'verify_all_groups'):
            self.assertFalse(r.publish_result(self.path,report,'fake',c,time.monotonic()+5,ready))
        self.assertEqual(report['status'],'CANCELLED');self.assertFalse(r.ACCEPTED_RECEIPT)
        self.assertFalse((self.path/'RESULT.pending.json').exists())
        self.assertNotIn('PASS',r.parse((self.path/'RESULT.json').read_bytes())['hypotheses'].values())
    def test_no_fallible_checks_after_atomic_acceptance(self):
        report,c,ready=self.publication_fixture();real_replace=r.os.replace
        def commit(src,dst):
            real_replace(src,dst)
            # Any post-commit resource/time call would now fail.
            r.disk_check=lambda:(_ for _ in ()).throw(AssertionError('post-commit disk check'))
            r.deadline_check=lambda *_:(_ for _ in ()).throw(AssertionError('post-commit deadline check'))
        with mock.patch.object(r,'verify',return_value={}),mock.patch.object(r,'verify_all_groups'),mock.patch.object(r,'disk_check',wraps=r.disk_check),mock.patch.object(r,'deadline_check',wraps=r.deadline_check),mock.patch.object(r.os,'replace',side_effect=commit):
            self.assertTrue(r.publish_result(self.path,report,'fake',c,time.monotonic()+5,ready))
        self.assertTrue(r.ACCEPTED_RECEIPT);self.assertEqual(report['status'],'COMPLETE_FRESH_PAIR')
        self.assertFalse((self.path/'RESULT.pending.json').exists())
        self.assertEqual(r.parse((self.path/'RESULT.json').read_bytes())['status'],'COMPLETE_FRESH_PAIR')

if __name__=='__main__':unittest.main(verbosity=2)
