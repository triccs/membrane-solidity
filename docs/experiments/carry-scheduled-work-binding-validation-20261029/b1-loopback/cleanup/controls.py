#!/usr/bin/env python3
"""Synthetic-only controls; prepared for parent execution, not run by author."""
import hashlib,importlib.util,json,pathlib,tempfile,unittest
from unittest import mock
SCRIPT=pathlib.Path('/private/tmp/cleanup_fbdb_archived_outputs.py')
SCRIPT_SHA='4194ce0f14cb351459e0690f0986885204daa0ec802b762499fffed8093ef4bc'
assert hashlib.sha256(SCRIPT.read_bytes()).hexdigest()==SCRIPT_SHA
spec=importlib.util.spec_from_file_location('cleanup_controls_subject',SCRIPT);subject=importlib.util.module_from_spec(spec);spec.loader.exec_module(subject)

class CleanupPreparationControls(unittest.TestCase):
 def test_authenticated_plan_parses_one_authenticated_read(self):
  raw=b'{"from_authenticated_read":true}'
  with mock.patch.object(subject,'PLAN_SHA',hashlib.sha256(raw).hexdigest()),mock.patch.object(subject,'read',return_value=({'sha256':hashlib.sha256(raw).hexdigest()},raw)) as read:
   self.assertEqual(subject.authenticated_plan(),{'from_authenticated_read':True});read.assert_called_once_with(subject.PLAN)
 def test_plan_hash_failure_precedes_json_parse(self):
  with mock.patch.object(subject,'read',return_value=({'sha256':'wrong'},b'not JSON')):
   with self.assertRaisesRegex(ValueError,'^plan pin differs$'):subject.authenticated_plan()
 def test_both_owned_namespaces_and_tmp_aliases_refuse(self):
  p={'fbdb_root':'/private/tmp/owned-fbdb','temporary_packet_root':'/private/tmp/owned-cbde'}
  for root in ['/private/tmp/owned-fbdb','/tmp/owned-fbdb','/private/tmp/owned-cbde','/tmp/owned-cbde']:
   with self.subTest(root=root):self.assertEqual(subject.consumer_reason('python read.py '+root+'/project/out/x.json',p),'owned cleanup namespace')
 def test_known_packet_reader_entrypoints_refuse(self):
  p={'fbdb_root':'/private/tmp/owned-fbdb','temporary_packet_root':'/private/tmp/owned-cbde'}
  for name in ['verify_packet.py','test_verify_packet.py','verify_binding_review_packet.py','test_verify_binding_review_packet.py','assemble_binding_review_packet.py','run_binding_review_publication.py']:
   with self.subTest(name=name):self.assertEqual(subject.consumer_reason('python '+name,p),'known packet-reader entrypoint')
 def test_unrelated_visible_command_is_not_a_consumer_claim(self):
  p={'fbdb_root':'/private/tmp/owned-fbdb','temporary_packet_root':'/private/tmp/owned-cbde'}
  self.assertIsNone(subject.consumer_reason('python /private/tmp/unrelated-read.py',p))
 def fixture(self,folder):
  root=pathlib.Path(folder).resolve(strict=True);target=root/'synthetic-target.json';target.write_bytes(b'synthetic only')
  metadata,_=subject.read(target);row=dict(path=str(target),bytes=metadata['bytes'],sha256=metadata['sha256'],member='synthetic/restoration-member',archive='synthetic-archive-reference')
  receipt=dict(complete=False,pending=None,removed=[]);path=root/'deletion-receipt.json';subject.atomic_receipt(path,receipt,initial=True)
  return target,row,metadata,receipt,path
 def test_identity_failure_keeps_valid_pending_target(self):
  with tempfile.TemporaryDirectory(prefix='cleanup-pure-control-') as folder:
   target,row,metadata,receipt,path=self.fixture(folder);bad=dict(metadata,identity=['mismatch'])
   with self.assertRaisesRegex(ValueError,'^last identity differs$'):subject.journaled_unlink(path,receipt,row,bad)
   saved=json.loads(path.read_bytes());self.assertEqual(saved['pending'],row);self.assertEqual(saved['removed'],[]);self.assertTrue(target.exists())
 def test_pending_is_durable_before_unlink_and_completed_after(self):
  with tempfile.TemporaryDirectory(prefix='cleanup-pure-control-') as folder:
   target,row,metadata,receipt,path=self.fixture(folder);original=subject.os.unlink
   def observed_unlink(p):
    saved=json.loads(path.read_bytes());self.assertEqual(saved['pending'],row);self.assertEqual(saved['removed'],[]);original(p)
   with mock.patch.object(subject.os,'unlink',side_effect=observed_unlink):subject.journaled_unlink(path,receipt,row,metadata)
   saved=json.loads(path.read_bytes());self.assertIsNone(saved['pending']);self.assertEqual(saved['removed'],[row]);self.assertFalse(target.exists())
 def test_interruption_after_unlink_retains_possible_pending_removal(self):
  with tempfile.TemporaryDirectory(prefix='cleanup-pure-control-') as folder:
   target,row,metadata,receipt,path=self.fixture(folder);original=subject.atomic_receipt;calls=[]
   def interrupted(p,value,initial=False):
    calls.append(1)
    if len(calls)==2:raise KeyboardInterrupt('synthetic interruption before completed receipt')
    return original(p,value,initial)
   with mock.patch.object(subject,'atomic_receipt',side_effect=interrupted):
    with self.assertRaises(KeyboardInterrupt):subject.journaled_unlink(path,receipt,row,metadata)
   self.assertFalse(target.exists());saved=json.loads(path.read_bytes());self.assertEqual(saved['pending'],row);self.assertEqual(saved['removed'],[])
 def test_atomic_replace_failure_preserves_previous_valid_receipt(self):
  with tempfile.TemporaryDirectory(prefix='cleanup-pure-control-') as folder:
   target,row,metadata,receipt,path=self.fixture(folder);old=path.read_bytes();receipt['pending']=row
   with mock.patch.object(subject.os,'replace',side_effect=OSError('synthetic replace failure')):
    with self.assertRaisesRegex(OSError,'synthetic replace failure'):subject.atomic_receipt(path,receipt)
   self.assertEqual(path.read_bytes(),old);self.assertIsNone(json.loads(path.read_bytes())['pending']);self.assertTrue(target.exists())

if __name__=='__main__':unittest.main(verbosity=2)
