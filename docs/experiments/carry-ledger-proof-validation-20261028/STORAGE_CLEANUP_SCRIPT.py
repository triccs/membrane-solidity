#!/usr/bin/env python3
"""Bounded archived compiler-copy cleanup; preview is the default."""
import argparse, fcntl, hashlib, json, os, pathlib, re, stat, subprocess, tarfile, time
BASE = pathlib.Path('/Users/EBmic/membrane-solidity/.claude/worktrees/cs3-stage5-source-conservation/docs/experiments/carry-maturity-ir-diagnostic-20261028')
ARCHIVE = BASE / 'evidence.tar.gz'
ARCHIVE_SHA = '19992fa483c27a8b1d69c9766f456ef8a0a0b324a51d38893c08e63a60999610'
PLAN_SHA = 'c85d2ab521259817dc78b60fcfeeb166365fc5c05b07b96676576e6cf51d0d3a'
ROOT = '/private/tmp/carry-ir-diagnostic-prepare-20261028-c95a141f206144d8b93691f70e2307d3/epoch/runs/'
PLAN = '/private/tmp/carry-archived-output-cleanup-plan.json'
RECEIPT = '/private/tmp/carry-archived-output-cleanup-receipt.json'
def require(ok, msg):
    if not ok: raise RuntimeError(msg)
def digest(data): return hashlib.sha256(data).hexdigest()
def canonical(obj): return json.dumps(obj, sort_keys=True, separators=(',', ':')).encode()
def identity(s): return (s.st_dev,s.st_ino,s.st_mode,s.st_nlink,s.st_size,s.st_mtime_ns,s.st_ctime_ns)
def open_parent(path):
    p = pathlib.PurePosixPath(path)
    require(p.is_absolute() and '..' not in p.parts, 'noncanonical path')
    fd = os.open('/', os.O_RDONLY | os.O_DIRECTORY)
    try:
        for part in p.parts[1:-1]:
            new = os.open(part, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=fd)
            os.close(fd); fd = new
        return fd, p.name
    except BaseException:
        os.close(fd); raise

def live(row):
    parent,name = open_parent(row['origin'])
    try:
        fd=os.open(name, os.O_RDONLY | os.O_NOFOLLOW, dir_fd=parent)
        try:
            before=os.fstat(fd)
            require(stat.S_ISREG(before.st_mode) and before.st_nlink == 1, 'not a single-link regular file')
            h=hashlib.sha256()
            while True:
                block=os.read(fd, 1024*1024)
                if not block: break
                h.update(block)
            after=os.fstat(fd)
            require(identity(before)==identity(after), 'file changed during read')
            require(after.st_size == row['bytes'] and h.hexdigest() == row['sha256'], 'live content mismatch')
            require(identity(os.stat(name,dir_fd=parent,follow_symlinks=False))==identity(after), 'live pathname changed')
            return identity(after)
        finally: os.close(fd)
    finally: os.close(parent)

def selected():
    require(digest(ARCHIVE.read_bytes()) == ARCHIVE_SHA, 'archive pin mismatch')
    manifest=json.loads((BASE/'EVIDENCE_MANIFEST.json').read_bytes())
    require(manifest['archive']['sha256']==ARCHIVE_SHA, 'manifest archive pin mismatch')
    candidates=[]
    for m in manifest['members']:
        p=pathlib.PurePosixPath(m['origin']); rel=m['origin'].removeprefix(ROOT)
        if not m['origin'].startswith(ROOT): continue
        parts=pathlib.PurePosixPath(rel).parts
        if len(parts)!=5 or not parts[0].startswith('ir-') or parts[1:3]!=('project','out'): continue
        if p.suffix!='.json' or not (p.parent.name.endswith('.t.sol') or p.parent.name.endswith('Fixture.sol')): continue
        row={k:m[k] for k in ('member','origin','bytes','sha256')}
        try: live(row)
        except (OSError,RuntimeError): continue
        candidates.append(row)
    rows=[]; total=0
    for row in sorted(candidates,key=lambda x:(-x['bytes'],x['origin'])):
        if len(rows)<32 and total+row['bytes']<=128*1024*1024:
            rows.append(row); total+=row['bytes']
    require(len(rows)==32 and total==45536347 and digest(canonical(rows))==PLAN_SHA, 'selection differs from pinned plan; stop')
    require(len({r['origin'] for r in rows})==len(rows), 'duplicate origins')
    with tarfile.open(ARCHIVE,'r:gz') as t:
        members=t.getmembers()
        for row in rows:
            matches=[m for m in members if m.name==row['member']]
            require(len(matches)==1 and matches[0].isreg() and matches[0].size==row['bytes'], 'archive member type/size mismatch')
            require(digest(t.extractfile(matches[0]).read())==row['sha256'], 'archive member hash mismatch')
    return rows

def idle():
    output=subprocess.check_output(['/bin/ps','-axo','pid=,comm='],text=True)
    for line in output.splitlines():
        fields=line.strip().split(None,1)
        if len(fields)!=2: continue
        name=os.path.basename(fields[1]).lower()
        require(not (name in ('forge','anvil','solc') or name.startswith('solc-')), 'Forge/solc/Anvil running: '+line.strip())
def disk():
    s=os.statvfs('/System/Volumes/Data')
    return {'free_bytes':s.f_bavail*s.f_frsize,'blocks':s.f_blocks,'fragment_bytes':s.f_frsize}
def save_receipt(fd, receipt):
    data=canonical(receipt)+b'\n'; os.lseek(fd,0,os.SEEK_SET)
    view=memoryview(data)
    while view:
        n=os.write(fd,view); require(n>0,'receipt write failed'); view=view[n:]
    os.ftruncate(fd,len(data)); os.fsync(fd)
def main():
    ap=argparse.ArgumentParser(description=__doc__); ap.add_argument('--apply',action='store_true'); args=ap.parse_args()
    lock=None
    if args.apply:
        lock=os.open('/private/tmp/carry-foundry-global.lock',os.O_RDWR|os.O_CREAT|os.O_NOFOLLOW,0o600)
        require(stat.S_ISREG(os.fstat(lock).st_mode) and os.fstat(lock).st_nlink==1,'unsafe lock')
        fcntl.flock(lock,fcntl.LOCK_EX|fcntl.LOCK_NB); idle()
    rows=selected(); payload=canonical(rows)
    try:
        fd=os.open(PLAN,os.O_WRONLY|os.O_CREAT|os.O_EXCL|os.O_NOFOLLOW,0o600)
    except FileExistsError:
        require(pathlib.Path(PLAN).read_bytes()==payload,'existing plan differs')
    else:
        with os.fdopen(fd,'wb') as f: f.write(payload); f.flush(); os.fsync(f.fileno())
    signatures={r['origin']:live(r) for r in rows}
    if not args.apply:
        print(json.dumps({'mode':'preview','files':len(rows),'logical_bytes':sum(r['bytes'] for r in rows),'plan':PLAN,'plan_sha256':digest(payload)})); return
    idle()
    receipt={'complete':False,'archive_sha256':ARCHIVE_SHA,'plan_sha256':PLAN_SHA,'selected':rows,'removed':[],'disk_before':disk(),'started_ns':time.time_ns()}
    fd=os.open(RECEIPT,os.O_WRONLY|os.O_CREAT|os.O_EXCL|os.O_NOFOLLOW,0o600)
    try:
        save_receipt(fd,receipt)
        for row in rows:
            idle(); require(live(row)==signatures[row['origin']],'identity changed since preflight')
            parent,name=open_parent(row['origin'])
            try:
                require(identity(os.stat(name,dir_fd=parent,follow_symlinks=False))==signatures[row['origin']],'identity changed immediately before unlink')
                os.unlink(name,dir_fd=parent)
            finally: os.close(parent)
            receipt['removed'].append(row); save_receipt(fd,receipt)
        receipt.update(complete=True,disk_after=disk(),finished_ns=time.time_ns()); save_receipt(fd,receipt)
    finally: os.close(fd)
    print(json.dumps({'receipt':RECEIPT,'complete':True,'removed':len(rows)}))
if __name__=='__main__': main()
