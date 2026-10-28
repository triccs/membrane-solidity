import copy,gzip,hashlib,importlib.util,json,tarfile,tempfile,unittest,io
from pathlib import Path
from verify_archive import safe_name,verify
class ArchiveControls(unittest.TestCase):
    def test_unsafe_names_rejected(self):
        for n in ['/x','../x','x/../y','x//y','./x','x\\y']:
            with self.assertRaises(ValueError):safe_name(n)
    def fixture(self,root,kind=None,duplicate=False):
        p=root/'evidence.tar.gz';body=b'evidence';origin=root/'origin';origin.write_bytes(body)
        with p.open('wb') as raw:
            with gzip.GzipFile(filename='',mode='wb',fileobj=raw,mtime=0) as gz:
                with tarfile.open(fileobj=gz,mode='w|',format=tarfile.PAX_FORMAT) as t:
                    for _ in range(2 if duplicate else 1):
                        info=tarfile.TarInfo('payload');info.mode=0o644;info.size=len(body)
                        if kind=='symlink':info.type=tarfile.SYMTYPE;info.linkname='/tmp/elsewhere';info.size=0
                        if kind=='unsafe':info.name='../payload'
                        t.addfile(info,io.BytesIO(body) if info.isfile() else None)
        m={'archive':{'member_count':1,'bytes':p.stat().st_size,'sha256':hashlib.sha256(p.read_bytes()).hexdigest(),'payload_bytes':len(body)},'members':[{'member':'payload','origin':str(origin),'bytes':len(body),'sha256':hashlib.sha256(body).hexdigest()}]};mp=root/'manifest.json';mp.write_text(json.dumps(m));return p,mp,m
    def test_regular_positive_and_origins(self):
        with tempfile.TemporaryDirectory(dir="/private/tmp") as d:
            a,m,_=self.fixture(Path(d));self.assertEqual(verify(a,m,True)['member_count'],1)
    def test_duplicate_member_rejected(self):
        with tempfile.TemporaryDirectory(dir="/private/tmp") as d:
            a,m,_=self.fixture(Path(d),duplicate=True)
            with self.assertRaises(ValueError):verify(a,m)
    def test_symlink_header_rejected(self):
        with tempfile.TemporaryDirectory(dir="/private/tmp") as d:
            a,m,_=self.fixture(Path(d),'symlink')
            with self.assertRaises(ValueError):verify(a,m)
    def test_unsafe_header_rejected(self):
        with tempfile.TemporaryDirectory(dir="/private/tmp") as d:
            a,m,_=self.fixture(Path(d),'unsafe')
            with self.assertRaises(ValueError):verify(a,m)
    def test_changed_payload_hash_rejected(self):
        with tempfile.TemporaryDirectory(dir="/private/tmp") as d:
            a,m,j=self.fixture(Path(d));j['members'][0]['sha256']='bad';m.write_text(json.dumps(j))
            with self.assertRaises(ValueError):verify(a,m)
    def test_changed_current_origin_rejected(self):
        with tempfile.TemporaryDirectory(dir="/private/tmp") as d:
            a,m,j=self.fixture(Path(d));Path(j['members'][0]['origin']).write_text('changed')
            with self.assertRaises(ValueError):verify(a,m,True)
if __name__=='__main__':unittest.main(verbosity=2)
