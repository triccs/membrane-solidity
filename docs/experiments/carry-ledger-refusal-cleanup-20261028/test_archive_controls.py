"""Pure archive rejection controls; no native tools or installed framework imports."""
import hashlib,io,json,tarfile,tempfile,unittest
from pathlib import Path
import verify_archive as v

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
class RefusalControls(unittest.TestCase):
    def baseline(self):return {'exit_code':2,'classification':'INCONCLUSIVE','semantic_credit':False,'resource_abort':False,'timed_out':False,'owned_groups_confirmed_gone':True,'terminal_cancellation_cutoff_sealed':True}
    def test_strict_refusal_positive(self):v.status(self.baseline(),False)
    def test_bool_exit_rejected(self):
        d=self.baseline();d['exit_code']=True
        with self.assertRaises(ValueError):v.status(d,False)
    def test_credit_cannot_be_promoted(self):
        d=self.baseline();d['semantic_credit']=True
        with self.assertRaises(ValueError):v.status(d,False)
    def test_truthy_cleanup_rejected(self):
        d=self.baseline();d['owned_groups_confirmed_gone']=1
        with self.assertRaises(ValueError):v.status(d,False)
    def test_gzip_uncompressed_bound_rejected(self):
        with self.assertRaises(ValueError):v.compiler_from_gzip(b'', '0'*64,v.FILE_CAP+1)
class ArtifactBindingControls(unittest.TestCase):
    def pair(self):
        artifact={'abi':[],'storageLayout':{},'rawMetadata':'{}','bytecode':{'object':'0x01','linkReferences':{}},'deployedBytecode':{'object':'0x02','linkReferences':{},'immutableReferences':{}}}
        compiled={'abi':[],'storageLayout':{},'metadata':'{}','evm':{'bytecode':{'object':'01','linkReferences':{}},'deployedBytecode':{'object':'02','linkReferences':{},'immutableReferences':{}}}}
        return artifact,compiled
    def test_exact_reference_presence_positive(self):v.artifact_binding(*self.pair())
    def test_absent_reference_not_empty(self):
        a,b=self.pair();del b['evm']['bytecode']['linkReferences']
        with self.assertRaises(ValueError):v.artifact_binding(a,b)
    def test_reference_boolean_not_integer(self):
        a,b=self.pair();a['deployedBytecode']['immutableReferences']={'x':[{'start':True,'length':32}]};b['evm']['deployedBytecode']['immutableReferences']={'x':[{'start':1,'length':32}]}
        with self.assertRaises(ValueError):v.artifact_binding(a,b)
if __name__=='__main__':unittest.main()
