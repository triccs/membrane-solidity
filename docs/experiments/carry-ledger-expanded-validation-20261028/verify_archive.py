"""Standalone regular-member archive verifier; never extracts or launches processes."""
from pathlib import Path,PurePosixPath
import argparse,gzip,hashlib,json,tarfile,stat

def safe_name(name):
    p=PurePosixPath(name)
    if not name or '\\' in name or '\x00' in name or p.is_absolute() or any(x in ('','.','..') for x in name.split('/')) or str(p)!=name:raise ValueError('unsafe member name')
    return name

def sha(path):
    h=hashlib.sha256()
    with Path(path).open('rb') as f:
        for b in iter(lambda:f.read(65536),b''):h.update(b)
    return h.hexdigest()

def regular(path):
    path=Path(path)
    if any(p.is_symlink() for p in (path,*path.parents)) or not stat.S_ISREG(path.stat().st_mode):raise ValueError('nonregular/symlink origin')
    return path

def verify(archive,manifest,check_origins=False):
    regular(archive);regular(manifest);m=json.loads(Path(manifest).read_bytes());items=m['members'];expected={}
    for item in items:
        n=safe_name(item['member'])
        if n in expected:raise ValueError('duplicate manifest member')
        expected[n]=item
    if len(items)!=m['archive']['member_count'] or sha(archive)!=m['archive']['sha256'] or Path(archive).stat().st_size!=m['archive']['bytes']:raise ValueError('archive identity mismatch')
    with Path(archive).open('rb') as f:
        head=f.read(10)
        if head[:4]!=b'\x1f\x8b\x08\x00' or head[4:8]!=bytes(4):raise ValueError('nondeterministic gzip header')
    seen=set();payload=0
    with tarfile.open(archive,'r|gz') as tar:
        for member in tar:
            name=safe_name(member.name)
            if name in seen or name not in expected:raise ValueError('duplicate/unexpected archive member')
            seen.add(name);item=expected[name]
            if not member.isfile() or member.type!=tarfile.REGTYPE or member.mode!=0o644 or member.uid!=0 or member.gid!=0 or member.uname or member.gname or member.mtime!=0 or member.linkname:raise ValueError('unsafe/nondeterministic tar header')
            if set(member.pax_headers)-{'path'} or ('path' in member.pax_headers and member.pax_headers['path']!=name):raise ValueError('unexpected extended header')
            if member.size!=item['bytes']:raise ValueError('member size mismatch')
            f=tar.extractfile(member);h=hashlib.sha256();n=0
            for chunk in iter(lambda:f.read(65536),b''):h.update(chunk);n+=len(chunk)
            if n!=item['bytes'] or h.hexdigest()!=item['sha256']:raise ValueError('member hash mismatch')
            payload+=n
            if check_origins:
                p=regular(item['origin'])
                if p.stat().st_size!=n or sha(p)!=item['sha256']:raise ValueError('current origin differs')
    if seen!=set(expected) or payload!=m['archive']['payload_bytes']:raise ValueError('incomplete archive')
    return {'status':'PASS','member_count':len(seen),'payload_bytes':payload,'archive_sha256':m['archive']['sha256'],'origins_checked':check_origins,'scope':'archive integrity only; no semantic gate or portable runtime claim'}
if __name__=='__main__':
    p=argparse.ArgumentParser();p.add_argument('archive',type=Path);p.add_argument('manifest',type=Path);p.add_argument('--check-origins',action='store_true');a=p.parse_args();print(json.dumps(verify(a.archive,a.manifest,a.check_origins),indent=2))
