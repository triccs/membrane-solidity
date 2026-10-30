from pathlib import Path,PurePosixPath
import hashlib,json,tarfile,time,shutil,uuid
ROOT=Path('/Users/EBmic/membrane-solidity/.claude/worktrees/cs3-stage5-source-conservation/docs/experiments/carry-maturity-acceptance-checks/extra-regressions')
archive=ROOT/'evidence.tar.gz';manifest_path=ROOT/'ARCHIVE_MANIFEST.json';started=time.monotonic()
def need(v,m):
 if not v:raise ValueError(m)
def sha(p):
 h=hashlib.sha256()
 with Path(p).open('rb') as f:
  while b:=f.read(1024**2):h.update(b)
 return h.hexdigest()
def checkpoint():
 need(time.monotonic()-started<60,'60-second inspection deadline')
 need(shutil.disk_usage('/private/tmp').free>=2*1024**3,'aggregate2GiB disk reserve')
manifest=json.loads(manifest_path.read_bytes());manifest_sha=sha(manifest_path)
need(archive.stat().st_size==manifest['archive_bytes']==4163570,'archive size')
need(sha(archive)==manifest['archive_sha256']=='ad54a4dfe17cdd6096c8e1882ceef8f75906650dc6f74d2711134cea86cb29f1','archive pin')
rows={x['path']:x for x in manifest['members']};need(len(rows)==len(manifest['members'])==572,'manifest members')
roots={'original':'runs/original-69a6943fd93c4f459647f10eab9227b8/project','candidate':'runs/candidate-8b6baf12e1d14e20a3f58d3d16000334/project'}
pins={('original','CuratorCarryLedger'):'b8c015b0cad74c1912403e83a3cdb966016d29ca2e86c6902924a6bf75b770aa',('candidate','CuratorCarryLedger'):'2f29bb283cd6428f606c5198c06907e8c17f58738711c6346b1961592dd60faf',('original','CuratorIncentiveFacet'):'51812479ef1c1aafb1e23267b1a20ba6065e456b2a57657767d1ec87fb8f0bd8',('candidate','CuratorIncentiveFacet'):'997fcccbbc8b004231eee1c6a441cc5cf7292399bd01d6b915dc2b18989bbc64'}
selected={}
for (variant,name),pin in pins.items():
 member=roots[variant]+'/out/'+name+'.sol/'+name+'.json';need(rows[member]['sha256']==pin,'artifact manifest pin');selected[member]=(variant+'/'+name+'.json',pin)
for variant,pin in [('original','fec1a31a6931c482f8c92aca32c366a65790624b949a8c1a4ce581c232b7cba8'),('candidate','49d785b0ec4081db10e018ccf6824dd8907dc0881e2b65c9cc135adf57cc0c13')]:
 member=roots[variant]+'/contracts/vaults/CuratorCarryLedger.sol';need(rows[member]['sha256']==pin,'source manifest pin');selected[member]=(variant+'/CuratorCarryLedger.sol',pin)
need(sum(rows[n]['bytes'] for n in selected)<2*1024**2,'selected total cap');need(all(rows[n]['bytes']<=1024**2 for n in selected),'per-member cap')
checkpoint();need(shutil.disk_usage('/private/tmp').free-sum(rows[n]['bytes'] for n in selected)>=2*1024**3,'pre-write reserve')
out=Path('/private/tmp')/('carry-paired-selected-20261030-'+uuid.uuid4().hex);out.mkdir();seen=set();saved=[];header_total=0
with tarfile.open(archive,mode='r|gz') as tar:
 for member in tar:
  checkpoint();name=member.name;p=PurePosixPath(name)
  need(name in rows and name not in seen and not p.is_absolute() and '..' not in p.parts,'unexpected/duplicate/unsafe header')
  need(member.isfile() and not member.issym() and not member.islnk() and member.size==rows[name]['bytes'],'header type/size')
  seen.add(name);header_total+=member.size;need(header_total<=128*1024**2,'raw header aggregate cap')
  if name not in selected:continue
  local,pin=selected[name];stream=tar.extractfile(member);need(stream is not None,'missing payload')
  raw=stream.read(member.size+1);need(len(raw)==member.size and hashlib.sha256(raw).hexdigest()==pin,'selected payload pin')
  dest=out/local;dest.parent.mkdir(parents=True,exist_ok=True)
  with dest.open('xb') as f:f.write(raw)
  saved.append({'archive_member':name,'local_path':str(dest),'bytes':len(raw),'sha256':pin})
need(seen==set(rows) and len(saved)==6,'incomplete selection or header inventory');checkpoint()
need(sha(archive)==manifest['archive_sha256'] and sha(manifest_path)==manifest_sha,'archive/manifest changed')
receipt={'scope':'Bounded selected payload inspection only. Six payload hashes and572 regular header sizes validated; other payload hashes NOT reverified. No compiler/native/solver run or path extraction.','archive':str(archive),'archive_sha256':manifest['archive_sha256'],'manifest_sha256':manifest_sha,'header_count':len(seen),'header_raw_bytes':header_total,'selected':saved,'elapsed_seconds':time.monotonic()-started,'disk_free_bytes':shutil.disk_usage('/private/tmp').free,'limits':{'deadline_seconds':60,'per_member_bytes':1024**2,'selected_total_bytes':2*1024**2,'raw_header_bytes':128*1024**2,'aggregate_disk_reserve_bytes':2*1024**3}}
(out/'SELECTION_RECEIPT.json').write_text(json.dumps(receipt,indent=2,sort_keys=True)+'\n');(out/'select_inputs.py').write_bytes(Path(__file__).read_bytes())
print(json.dumps({'directory':str(out),'selected_payloads':len(saved),'selected_bytes':sum(x['bytes'] for x in saved),'raw_header_bytes':header_total,'seconds':receipt['elapsed_seconds'],'receipt_sha256':sha(out/'SELECTION_RECEIPT.json')}))
