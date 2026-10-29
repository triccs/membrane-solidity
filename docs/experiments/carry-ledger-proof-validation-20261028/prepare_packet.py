"""Reviewed-parent-only staging/streaming from immutable source selection.
Default prints a plan; neither archive nor staging happens without explicit flag.
"""
from pathlib import Path
import argparse,gzip,hashlib,json,shutil,tarfile
ROOT=Path(__file__).resolve().parent
FILE_CAP=32*1024**2;TOTAL_CAP=128*1024**2;ARCHIVE_CAP=64*1024**2;FLOOR=1024**3
def sha(p):
 with p.open('rb') as f:return hashlib.file_digest(f,'sha256').hexdigest()
def inspect(plan):
 entries={x['member']:x for x in plan['members']}
 if len(entries)!=213 or len(entries)!=plan['selected_count']:raise ValueError('frozen selection count')
 total=0
 for name,x in entries.items():
  p=Path(x['origin']);n=Path(name);total+=x['bytes']
  if n.is_absolute() or '..' in n.parts or n.as_posix()!=name or not p.is_file() or any(q.is_symlink() for q in (p,*p.parents)):raise ValueError('unsafe member/origin')
  if x['bytes']>FILE_CAP or total>TOTAL_CAP or p.stat().st_size!=x['bytes'] or sha(p)!=x['sha256']:raise ValueError('source bound/pin changed')
 if total!=plan['payload_bytes']:raise ValueError('payload sum')
 return entries
class Capped:
 def __init__(self,f):self.f=f;self.n=0
 def write(self,b):
  if self.n+len(b)>=ARCHIVE_CAP:raise ValueError('gzip archive cap')
  n=self.f.write(b);self.n+=n;return n
 def flush(self):self.f.flush()
 def tell(self):return self.n
if __name__=='__main__':
 p=argparse.ArgumentParser();g=p.add_mutually_exclusive_group();g.add_argument('--archive',action='store_true');g.add_argument('--stage',type=Path);a=p.parse_args();plan=json.loads((ROOT/'SOURCE_SELECTION.json').read_bytes());entries=inspect(plan)
 if not a.archive and a.stage is None:print(json.dumps({'status':'PLAN ONLY','members':len(entries),'payload_bytes':plan['payload_bytes'],'caps':plan['caps']},indent=2));raise SystemExit(0)
 if shutil.disk_usage('/System/Volumes/Data').free-plan['payload_bytes']<FLOOR:raise ValueError('packing/staging Data floor')
 if a.stage:
  if any(q.is_symlink() for q in (a.stage,*a.stage.parents)):raise ValueError('stage symlink')
  a.stage.mkdir(parents=False,exist_ok=False)
  for name,x in entries.items():
   dst=a.stage/name;dst.parent.mkdir(parents=True,exist_ok=True);shutil.copyfile(x['origin'],dst)
   if sha(dst)!=x['sha256'] or sha(Path(x['origin']))!=x['sha256']:raise ValueError('stage identity')
  print(json.dumps({'stage':str(a.stage),'members':len(entries),'scope':'reviewed sources only; no tools executed'}));raise SystemExit(0)
 target=ROOT/'evidence.tar.gz';minimum=None
 with target.open('xb') as f:
  with gzip.GzipFile(filename='',mode='wb',fileobj=Capped(f),compresslevel=9,mtime=0) as gz:
   with tarfile.open(fileobj=gz,mode='w|',format=tarfile.PAX_FORMAT) as tar:
    for name,x in sorted(entries.items()):
     free=shutil.disk_usage('/System/Volumes/Data').free;minimum=free if minimum is None else min(minimum,free)
     if free<FLOOR:raise ValueError('Data floor')
     origin=Path(x['origin'])
     if sha(origin)!=x['sha256']:raise ValueError('origin before differs')
     item=tarfile.TarInfo(name);item.size=x['bytes'];item.mode=0o644;item.uid=item.gid=0;item.uname=item.gname='';item.mtime=0
     with origin.open('rb') as stream:tar.addfile(item,stream)
     if sha(origin)!=x['sha256']:raise ValueError('origin after differs')
 manifest={'status':'PACKAGED parent strict review pending; distinct calibration epochs no score/adoption','archive':{'file':target.name,'bytes':target.stat().st_size,'sha256':sha(target),'member_count':len(entries),'payload_bytes':plan['payload_bytes'],'cap_bytes':ARCHIVE_CAP,'minimum_free_Data_bytes':minimum,'floor_bytes':FLOOR},'dependencies':plan['dependencies'],'members':[entries[n] for n in sorted(entries)]}
 (ROOT/'EVIDENCE_MANIFEST.json').write_text(json.dumps(manifest,indent=2)+'\n');print(json.dumps(manifest['archive'],indent=2))
