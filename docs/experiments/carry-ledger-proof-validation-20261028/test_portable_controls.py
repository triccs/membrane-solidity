"""Pure archive rejection controls; no native tools or installed framework imports."""
import hashlib,io,json,tarfile,tempfile,unittest
from pathlib import Path
import verify_evidence as v

class Controls(unittest.TestCase):
    def fixture(self,kind='ok'):
        td=tempfile.TemporaryDirectory();self.addCleanup(td.cleanup);p=Path(td.name)/'evidence.tar.gz';data=b'{}';name='../escape' if kind=='path' else 'sample.json'
        with tarfile.open(p,'w:gz') as t:
            m=tarfile.TarInfo(name);m.size=len(data);m.mode=0o644
            if kind=='mode':m.mode=0o755
            if kind=='link':m.type=tarfile.SYMTYPE;m.linkname='target';m.size=0
            t.addfile(m,io.BytesIO(data) if m.isfile() else None)
            if kind=='duplicate':t.addfile(m,io.BytesIO(data))
        manifest={'archive':{'bytes':p.stat().st_size,'sha256':v.sha(p),'payload_bytes':len(data),'member_count':1},'members':[{'member':name,'bytes':len(data),'sha256':hashlib.sha256(data).hexdigest(),'origin':'/unavailable'}]}
        if kind=='hash':manifest['members'][0]['sha256']='0'*64
        if kind=='missing':manifest['members'].append({'member':'missing','bytes':0,'sha256':'0'*64})
        return p,manifest
    def test_valid(self):v.verify(*self.fixture(),False,False)
    def reject(self,kind):
        with self.assertRaises(ValueError):v.verify(*self.fixture(kind),False,False)
    def test_hash(self):self.reject('hash')
    def test_path(self):self.reject('path')
    def test_link(self):self.reject('link')
    def test_duplicate(self):self.reject('duplicate')
    def test_missing(self):self.reject('missing')
    def test_header(self):self.reject('mode')
class ReceiptControls(unittest.TestCase):
    def fixture(self):
        return {'exit_code':0,'classification':'DETECTED','semantic_credit':True,'semantic_credit_units':1,'resource_abort':False,'timed_out':False,'owned_groups_confirmed_gone':True,'terminal_cancellation_cutoff_sealed':True,'post_control_completed':True,'witness_oracle_decision':{'complete_execution':False,'fuzz_credit_enabled':False,'fuzz_failure_candidates':[],'semantic_credit':True,'semantic_credit_units':1,'verdict':'DETECTED'}}
    def test_valid_incomplete_deterministic_shape(self):v.receipt_status(self.fixture(),False)
    def test_boolean_credit_units_rejected(self):
        d=self.fixture();d['semantic_credit_units']=True
        with self.assertRaises(ValueError):v.receipt_status(d,False)
    def test_missing_positive_after_rejected(self):
        d=self.fixture();d['post_control_completed']=False
        with self.assertRaises(ValueError):v.receipt_status(d,False)
    def test_false_completeness_rejected(self):
        with self.assertRaises(ValueError):v.receipt_status(self.fixture(),True)
    def test_fuzz_credit_cannot_be_enabled(self):
        d=self.fixture();d['witness_oracle_decision']['fuzz_credit_enabled']=True
        with self.assertRaises(ValueError):v.receipt_status(d,False)
if __name__=='__main__':unittest.main()
