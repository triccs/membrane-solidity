"""Preparation only. No compiler/test/solver/archive subprocesses."""
from pathlib import Path
import hashlib,json,os,re,subprocess
ROOT=Path('/Users/EBmic/membrane-solidity/.claude/worktrees/cs3-stage5-source-conservation')
OUT=Path(__file__).parent
HEAD='cd819a791590801745df235bc2bb024d2e85f5df'
def sha(p):return hashlib.sha256(Path(p).read_bytes()).hexdigest()
def save(n,x):(OUT/n).write_text(json.dumps(x,sort_keys=True,indent=2)+'\n')
def git(*a):return subprocess.check_output(['/usr/bin/git','-C',str(ROOT),*a]).decode().strip()
assert git('rev-parse','HEAD')==HEAD
assert git('branch','--show-current')=='feat/carry-scheduled-work-binding'
old=Path('/private/tmp/carry-kswb-coverage-prep-20261030-f20dcaab/FROZEN_PLAN.json')
p=json.loads(old.read_bytes())
# Retain the previous authenticated compile superset, but rebind every actual
# non-library leaf to current source bytes. Source import changes fail closed.
files={}
for rel,item in p['files'].items():
 f=Path(item['origin']) if rel.startswith('lib/') else ROOT/rel
 assert f.is_file() and not f.is_symlink(),str(f)
 raw=f.read_bytes()
 if rel.endswith('.sol'):
  prior=Path(item['origin']).read_bytes()
  assert re.findall(rb'\bimport\b[^;]*;',raw)==re.findall(rb'\bimport\b[^;]*;',prior),'imports changed'
 files[rel]={'origin':str(f),'bytes':len(raw),'sha256':hashlib.sha256(raw).hexdigest()}
base={'source_root':str(ROOT),'head':HEAD,'branch':git('branch','--show-current'),'status_porcelain':git('status','--porcelain'),'compiler_sources':p['compiler_sources'],'files':files,'import_edges':p['import_edges'],'historical_plan':{'path':str(old),'sha256':sha(old)},'limitation':'compile graph is preserved historical superset; parent must independently recompute imports before execution'}
save('CURRENT_INPUTS.json',base)
target='test/KeeperScheduledWorkBinding.t.sol';binding='contracts/lib/KeeperScheduledWorkBinding.sol'
for case in ('baseline','proposal','proposal-M03'):
 d=OUT/case;d.mkdir(exist_ok=True); test=(ROOT/target).read_bytes();lib=(ROOT/binding).read_bytes()
 if case!='baseline':
  temp=d/target;temp.parent.mkdir(parents=True,exist_ok=True);temp.write_bytes(test)
  patch=ROOT/'docs/experiments/carry-binding-refinement-review-20261030/PROPOSED_TEST.patch'
  subprocess.run(['/usr/bin/patch','--batch','--fuzz=0','-p1','-i',str(patch)],cwd=d,check=True,stdout=subprocess.PIPE,stderr=subprocess.PIPE)
  test=temp.read_bytes()
 if case=='proposal-M03':
  before=b's.activeDemandId = demandId;';assert lib.count(before)==1
  lib=lib.replace(before,b's.activeDemandId = d.rootId;',1)
 for rel,raw in ((target,test),(binding,lib)):
  f=d/rel;f.parent.mkdir(parents=True,exist_ok=True);f.write_bytes(raw)
 selected=dict(files)
 for rel in (target,binding):
  f=d/rel;selected[rel]={'origin':str(f),'bytes':f.stat().st_size,'sha256':sha(f)}
 save(case+'/INPUTS.json',dict(base,files=selected,case=case))
pins=json.loads(Path('/private/tmp/carry-boundary-validation-prep-20261028-8489c14a48d544ffb22779f65b1b4e3d/INPUT_MANIFEST.json').read_bytes())['pins']
for k,v in pins.items():assert sha(v['path'])==v['sha256'],k
paths=[Path('/private/tmp/carry-kswb-semantic-adapter-prep-20261030-f20dcaab/native_pilot.py'),old.parent/'coverage_profile.py',ROOT/'docs/experiments/carry-binding-refinement-review-20261030/PROPOSED_TEST.patch',ROOT/'docs/experiments/carry-binding-refinement-review-20261030/historical/M03_ACTIVE_ID.patch']
save('TOOL_PINS.json',{'tools':pins,'machinery':{str(f):{'bytes':f.stat().st_size,'sha256':sha(f)} for f in paths}})
print('prepared inputs only; native execution NOT RUN')
