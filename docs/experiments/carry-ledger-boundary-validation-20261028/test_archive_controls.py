"""Small archive-verifier controls; no compiler, subprocess or real packet comparison."""
import hashlib,importlib.util,json,tarfile,tempfile,unittest
from pathlib import Path
from unittest.mock import patch
ROOT=Path(__file__).resolve().parent
spec=importlib.util.spec_from_file_location('archive_verifier',ROOT/'verify_archive.py');a=importlib.util.module_from_spec(spec);spec.loader.exec_module(a)
class ArchiveControls(unittest.TestCase):
    def fixture(self,root,name='payload.txt'):
        src=root/'source';src.write_bytes(b'payload');archive=root/'evidence.tar.gz'
        with tarfile.open(archive,'w:gz',format=tarfile.PAX_FORMAT) as t:
            i=tarfile.TarInfo(name);i.size=7;i.mode=420;i.uid=i.gid=0;i.uname=i.gname='';i.mtime=0
            with src.open('rb') as f:t.addfile(i,f)
        manifest={'archive':{'bytes':archive.stat().st_size,'sha256':hashlib.sha256(archive.read_bytes()).hexdigest(),'payload_bytes':7,'member_count':1},'members':[{'member':name,'origin':str(src),'bytes':7,'sha256':hashlib.sha256(b'payload').hexdigest()}]}
        return archive,manifest
    def test_valid_payload_and_current_origin(self):
        with tempfile.TemporaryDirectory(dir=ROOT) as d:
            p,m=self.fixture(Path(d));self.assertEqual(a.verify(p,m,True,False)['members'],1)
    def test_wrong_payload_or_missing_origin_refused(self):
        with tempfile.TemporaryDirectory(dir=ROOT) as d:
            p,m=self.fixture(Path(d));m['members'][0]['sha256']='0'*64
            with self.assertRaises(ValueError):a.verify(p,m,False,False)
            m['members'][0]['sha256']=hashlib.sha256(b'payload').hexdigest();Path(m['members'][0]['origin']).unlink()
            with self.assertRaises(ValueError):a.verify(p,m,True,False)
    def test_unsafe_member_refused(self):
        with tempfile.TemporaryDirectory(dir=ROOT) as d:
            p,m=self.fixture(Path(d),'../escape')
            with self.assertRaises(ValueError):a.verify(p,m,False,False)
    def test_bounded_payload_refused(self):
        with tempfile.TemporaryDirectory(dir=ROOT) as d:
            p,m=self.fixture(Path(d))
            with patch.object(a,'FILE_CAP',6):
                with self.assertRaises(ValueError):a.verify(p,m,False,False)
    def altered_archive(self,root,mode=420,kind=tarfile.REGTYPE,duplicate=False,name='payload.txt'):
        archive,manifest=self.fixture(root,name)
        with tarfile.open(archive,'w:gz',format=tarfile.PAX_FORMAT) as t:
            for _ in range(2 if duplicate else 1):
                info=tarfile.TarInfo(name);info.type=kind;info.mode=mode;info.uid=info.gid=0;info.uname=info.gname='';info.mtime=0
                if kind==tarfile.REGTYPE:
                    info.size=7
                    with (root/'source').open('rb') as f:t.addfile(info,f)
                else:info.linkname='outside';t.addfile(info)
        manifest['archive']['bytes']=archive.stat().st_size;manifest['archive']['sha256']=hashlib.sha256(archive.read_bytes()).hexdigest()
        return archive,manifest
    def test_noncanonical_header_refused(self):
        with tempfile.TemporaryDirectory(dir=ROOT) as d:
            p,m=self.altered_archive(Path(d),mode=493)
            with self.assertRaises(ValueError):a.verify(p,m,False,False)
    def test_symlink_header_refused(self):
        with tempfile.TemporaryDirectory(dir=ROOT) as d:
            p,m=self.altered_archive(Path(d),kind=tarfile.SYMTYPE)
            with self.assertRaises(ValueError):a.verify(p,m,False,False)
    def test_duplicate_member_refused(self):
        with tempfile.TemporaryDirectory(dir=ROOT) as d:
            p,m=self.altered_archive(Path(d),duplicate=True)
            with self.assertRaises(ValueError):a.verify(p,m,False,False)
if __name__=='__main__':unittest.main()
