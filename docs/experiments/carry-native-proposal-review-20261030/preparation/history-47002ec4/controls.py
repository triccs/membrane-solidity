"""Bounded pure/simulated controls only; no actual OS enforcement validation."""
import importlib.util,json,os,sys,unittest,tempfile,signal
from pathlib import Path
from unittest.mock import patch
ROOT=Path(__file__).parent
s=importlib.util.spec_from_file_location('driver',ROOT/'driver.py');d=importlib.util.module_from_spec(s);s.loader.exec_module(d)
class Controls(unittest.TestCase):
 @classmethod
 def setUpClass(cls):cls.b,cls.a,cls.g,cls.h,cls.x,cls.pins=d.modules()
 def test_recursive_closure_and_compiled_runtime_inventory(self):
  p=d.fresh(self.b,self.g);self.assertEqual(len(p['compiler_sources']),54);self.assertEqual(sum(map(len,p['expected_suite_tests'].values())),38)
  cmd=d.command(self.b,self.pins,Path('/owned/project'));self.assertEqual(cmd[cmd.index('--match-test')+1],'^'+d.TEST+'$');self.assertIn('-vvvv',cmd)
 def test_exact_case_substitutions(self):
  p=d.read(ROOT/'FRESH_PLAN.json');cases=d.cases(p);before=Path(p['files']['contracts/lib/KeeperScheduledWorkBinding.sol']['origin']).read_bytes()
  for name,q in cases:
   changed=[k for k in p['files'] if p['files'][k]['sha256']!=q['files'][k]['sha256']]
   self.assertEqual(set(changed),set() if name=='baseline' else ({d.ROOT} if name=='proposal' else {d.ROOT,'contracts/lib/KeeperScheduledWorkBinding.sol'}))
   if name=='proposal-M03':self.assertEqual(Path(q['files']['contracts/lib/KeeperScheduledWorkBinding.sol']['origin']).read_bytes(),before.replace(b's.activeDemandId = demandId;',b's.activeDemandId = d.rootId;',1))
 def fake_snapshot(self,free,ram=30,rss=0):
  rows=[{'pid':os.getpid(),'pgid':5,'rss_bytes':rss,'executable':'python'}]
  with patch.object(self.g,'probe',return_value='unused'),patch.object(self.g,'parse_processes',return_value=rows),patch.object(self.g,'parse_memory',return_value=ram),patch.object(self.g.shutil,'disk_usage',return_value=type('D',(),{'free':free})()):return self.g.snapshot({},pgid=5)
 def test_simulated_live_two_gib_disk_floor(self):
  self.assertEqual(self.g.DISK_FLOOR,2*1024**3)
  with self.assertRaises(self.g.ResourceAbort):self.fake_snapshot(2*1024**3-1)
  self.fake_snapshot(2*1024**3)
 def test_simulated_live_ram_rss(self):
  with self.assertRaises(self.g.ResourceAbort):self.fake_snapshot(3*1024**3,14)
  with self.assertRaises(self.g.ResourceAbort):self.fake_snapshot(3*1024**3,30,2*1024**3+1)
 def test_simulated_shared_deadline(self):
  called=[];deadline=self.h.SampledDeadline(lambda:called.append(True),0,600,clock=lambda:600)
  with self.assertRaises(self.h.SymbolicTimeout):deadline()
  self.assertFalse(called)
 def test_simulated_parser_singleton_pass_and_partial_refusal(self):
  lines='Ran 1 test for '+d.ROOT+':'+d.SUITE+'\n[PASS] '+d.TEST+'() (gas: 1)\nSuite result: ok. 1 passed; 0 failed; 0 skipped; finished in 1ms\nRan 1 test suite in 1ms: 1 tests passed, 0 failed, 0 skipped (1 total tests)\n'
  self.assertEqual(self.a.parse_native(lines,{d.SUITE:[d.TEST]},{d.ROOT:d.SUITE})['total'],1)
  with self.assertRaises(ValueError):self.a.parse_native(lines.split('Suite result:')[0],{d.SUITE:[d.TEST]},{d.ROOT:d.SUITE})
 def test_terminal_reason_bounded_without_disk(self):
  writes=[]
  with patch.object(d.os,'write',side_effect=lambda fd,b:writes.append((fd,b))):d.terminal_stderr(OSError('no space\n'+('x'*10000)))
  self.assertEqual(writes[0][0],2);self.assertLessEqual(len(writes[0][1]),2049);self.assertTrue(writes[0][1].startswith(b'CARRY_PROPOSAL_INCONCLUSIVE'))
class PublicationControls(unittest.TestCase):
 """Simulated timing/I/O/cancellation; no native child or actual OS kill validation."""
 def run_publication(self,mode):
  tools=d.read(ROOT/'TOOL_PINS.json')['tools'];g=d.load(tools['guard']['path'],tools['guard']['sha256'],'publish_control_guard');h=d.load(tools['helper']['path'],tools['helper']['sha256'],'publish_control_helper')
  now=[0];deadline=h.SampledDeadline(lambda:None,0,600,clock=lambda:now[0]);report={'classification':'inconclusive','cases':[]};c=g.CancellationGuard(report)
  raw=d.receipt_bytes;writer=d.bounded_write;rename=d.os.replace;calls=[]
  def serialize(value):
   value=raw(value)
   if mode=='serialization':now[0]=601
   return value
  def write(path,value):
   writer(path,value)
   if path.name=='RESULT.pending.json':
    if mode=='write':now[0]=601
    if mode=='cancellation':c.handle(signal.SIGTERM,None)
  def validate():
   calls.append('validate')
   if mode=='postwrite':raise ValueError('simulated postwrite pins failure')
  def replace(source,target):
   if mode=='rename':raise OSError('simulated rename failure')
   rename(source,target)
  d.ACCEPTED_RECEIPT=False
  with tempfile.TemporaryDirectory(dir=ROOT,prefix='pure-publication-') as temp:
   run=Path(temp)
   with patch.object(d,'receipt_bytes',side_effect=serialize),patch.object(d,'bounded_write',side_effect=write),patch.object(d.os,'replace',side_effect=replace),patch.object(d,'terminal_stderr'):
    ok=d.publish_result(run,report,c,deadline,validate,lambda size:None,True)
   final=json.loads((run/'RESULT.json').read_bytes()) if (run/'RESULT.json').exists() else None
   self.assertFalse((run/'RESULT.pending.json').exists())
   if mode=='success':
    self.assertTrue(ok);self.assertEqual(final['exit_code'],0);self.assertEqual(calls,['validate']);self.assertTrue(d.ACCEPTED_RECEIPT)
   else:
    self.assertFalse(ok);self.assertFalse(d.ACCEPTED_RECEIPT);self.assertEqual(report['classification'],'inconclusive');self.assertEqual(final['classification'],'inconclusive');self.assertEqual(final['exit_code'],2)
  d.ACCEPTED_RECEIPT=False
 def test_simulated_delayed_serialization(self):self.run_publication('serialization')
 def test_simulated_delayed_write(self):self.run_publication('write')
 def test_simulated_postwrite_failure(self):self.run_publication('postwrite')
 def test_simulated_cancellation_during_write(self):self.run_publication('cancellation')
 def test_simulated_rename_failure(self):self.run_publication('rename')
 def test_simulated_atomic_success(self):self.run_publication('success')
if __name__=='__main__':unittest.main(verbosity=2)
