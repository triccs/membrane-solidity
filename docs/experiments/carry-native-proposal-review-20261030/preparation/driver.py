"""Three selected native diagnostics. Root-only --execute after independent review."""
import argparse,copy,fcntl,hashlib,importlib.util,json,os,re,shutil,sys,time
from pathlib import Path
HERE=Path(__file__).parent
SOURCE=Path('/Users/EBmic/membrane-solidity/.claude/worktrees/cs3-stage5-source-conservation')
HEAD='cd819a791590801745df235bc2bb024d2e85f5df'
TEST='test_PartialNativeClaimRollsBackReceiptsAndProgress'
SUITE='KeeperScheduledWorkBindingTest'
ROOT='test/KeeperScheduledWorkBinding.t.sol'
LIMIT=512*1024**2
RESERVE=2*1024**3
ACCEPTED_RECEIPT=False

def need(v,s):
 if not v:raise ValueError(s)
def sha(p):return hashlib.sha256(Path(p).read_bytes()).hexdigest()
def enc(x):return json.dumps(x,sort_keys=True,separators=(',',':')).encode()
def load(p,h,n):
 need(sha(p)==h,'module pin drift '+n)
 s=importlib.util.spec_from_file_location(n,p);m=importlib.util.module_from_spec(s);s.loader.exec_module(m);return m
def read(p):
 p=Path(p);need(p.is_file() and not any(q.is_symlink() for q in (p,*p.parents)),'nonphysical input')
 need(p.stat().st_size<=8*1024**2,'oversize metadata');return json.loads(p.read_bytes())
def pinned():
 manifest=read(HERE/'MANIFEST.json')
 for rel,v in manifest.items():need(sha(HERE/rel)==v['sha256'],'preparation drift '+rel)
 tools=read(HERE/'TOOL_PINS.json')
 for v in tools['tools'].values():need(sha(v['path'])==v['sha256'],'tool drift')
 return tools
def modules():
 t=pinned();m=t['machinery'];base=next(k for k in m if k.endswith('/coverage_profile.py'));pilot=next(k for k in m if k.endswith('/native_pilot.py'))
 b=load(base,m[base]['sha256'],'current_base');a=load(pilot,m[pilot]['sha256'],'current_parser')
 p=t['tools'];g=load(p['guard']['path'],p['guard']['sha256'],'current_guard');h=load(p['helper']['path'],p['helper']['sha256'],'current_deadline');x=load(p['extra_adapter']['path'],p['extra_adapter']['sha256'],'current_configs')
 g.DISK_FLOOR=RESERVE # Narrow upward-only resource adaptation; original source unchanged.
 return b,a,g,h,x,p

def git_environment(environ):
 clean={k:v for k,v in environ.items() if not k.upper().startswith('GIT_')}
 clean.update(GIT_CONFIG_NOSYSTEM='1',GIT_CONFIG_GLOBAL='/dev/null',GIT_OPTIONAL_LOCKS='0')
 return clean

def git_query(*args):
 import subprocess
 return subprocess.check_output(['/usr/bin/git','--no-replace-objects','-c','core.fsmonitor=false','-C',str(SOURCE),*args],env=git_environment(os.environ),timeout=3).decode().strip()

def authenticate_route():
 route=read(HERE/'GIT_ROUTE.json')
 need(route['top_level']==str(SOURCE),'frozen top level differs')
 for value in (SOURCE,Path(route['git_dir']),Path(route['common_dir'])):
  need(value.is_dir() and not any(p.is_symlink() for p in (value,*value.parents)),'nonphysical Git route')
 for path,item in route['files'].items():
  f=Path(path);need(f.is_file() and not any(p.is_symlink() for p in (f,*f.parents)),'nonphysical Git route metadata')
  need(f.stat().st_size==item['bytes'] and sha(f)==item['sha256'],'Git route metadata drift')
 dot=SOURCE/'.git';gd=Path(route['git_dir']);common=Path(route['common_dir'])
 need(dot.read_text().strip()=='gitdir: '+str(gd),'worktree gitdir pointer differs')
 need((gd/(gd/'commondir').read_text().strip()).resolve()==common,'worktree commondir pointer differs')
 need((gd/'gitdir').read_text().strip()==str(dot),'worktree backlink differs')
 need(git_query('rev-parse','--show-toplevel')==str(SOURCE),'Git top level changed')
 need(git_query('rev-parse','--absolute-git-dir')==str(gd),'Git worktree route changed')
 need(git_query('rev-parse','--path-format=absolute','--git-common-dir')==str(common),'Git common route changed')
 need(git_query('rev-parse','--show-object-format')=='sha1','Git object format changed')
 return route

def identity(b):
 route=authenticate_route()
 need(git_query('rev-parse','--verify','HEAD^{commit}')==HEAD and git_query('branch','--show-current')=='feat/carry-scheduled-work-binding','source epoch changed')
 current=read(HERE/'CURRENT_INPUTS.json');need(git_query('status','--porcelain')==current['status_porcelain'],'dirty state changed')
 files={rel:item for rel,item in current['files'].items() if not rel.startswith('lib/')}
 for rel,item in files.items():need(sha(SOURCE/rel)==item['sha256'],'source leaf changed '+rel)
 names=re.findall(r'\bfunction\s+(test\w+)\s*\(', (SOURCE/'test/KeeperScheduledWorkBindingMultiDemand.t.sol').read_text())
 need(authenticate_route()==route,'Git route changed during source authentication')
 need(git_query('rev-parse','--verify','HEAD^{commit}')==HEAD,'HEAD changed during authentication')
 return {'git_routing':route,'mode':'current-proposal-review-only','current_head':HEAD,'branch':current['branch'],'files':files,'new_test_names':names,'dirty_state':current['status_porcelain']}
def fresh(b,g):
 b.author_identity=lambda:identity(b)
 p=b.plan(g) # Existing recursive import/remapping walker and1231-library overlap validation.
 need(sum(map(len,p['expected_suite_tests'].values()))==38,'compiled function inventory differs')
 need(len(p['compiler_sources'])==54 and len(p['files'])==1250,'compile closure changed')
 return p

def cases(p):
 out=[]
 for name in ('baseline','proposal','proposal-M03'):
  c=read(HERE/name/'INPUTS.json');q=copy.deepcopy(p)
  for rel in (ROOT,'contracts/lib/KeeperScheduledWorkBinding.sol'):
   v=c['files'][rel];need(sha(v['origin'])==v['sha256'],'case leaf drift');q['files'][rel]=v
  out.append((name,q))
 return out

def command(b,pins,project):
 cmd=b.build_native_command(pins,project)
 i=cmd.index('--match-contract');cmd[i+1]='^'+SUITE+'$'
 i=cmd.index('--match-path');cmd[i+1]=ROOT
 cmd[cmd.index('-vv')]='-vvvv'
 cmd.extend(['--match-test','^'+TEST+'$'])
 return cmd

def data_bytes(root):
 total=0
 for p in root.rglob('*'):
  need(not p.is_symlink(),'symlink in owned data')
  st=p.stat();total+=max(st.st_size,st.st_blocks*512)
 return total

def terminal_stderr(exc):
 # This remains available when disk reserve prevents a terminal receipt.
 msg=('CARRY_PROPOSAL_INCONCLUSIVE '+type(exc).__name__+': '+str(exc)).replace('\n',' ')[:2048]+'\n'
 os.write(2,msg.encode('utf-8','replace'))

def receipt_bytes(record):
 return (json.dumps(record,indent=2,sort_keys=True,allow_nan=False)+'\n').encode()

def bounded_write(path,raw):
 need(len(raw)<=8*1024**2,'receipt exceeds8MiB')
 with path.open('xb') as f:f.write(raw)

def publish_result(run,report,c,deadline,validate,reserve,ready):
 """Atomic rename alone accepts success. No fallible checks follow that boundary."""
 global ACCEPTED_RECEIPT
 pending=run/'RESULT.pending.json';final=run/'RESULT.json'
 try:
  need(not pending.exists() and not final.exists(),'receipt already exists')
  need(ready,'three-case terminal checks incomplete')
  success=dict(report,classification='three-selected-cases-parent-review-required',exit_code=0,
   terminal_cancellation_cutoff_sealed=True,owned_groups_confirmed_gone=True,
   receipt_acceptance_boundary='Only atomic rename of RESULT.pending.json to RESULT.json accepts this record. No fallible checks follow acceptance.',
   receipt_timing_scope='elapsed_seconds describes terminal preparation. Serialization/write/postwrite validation share the same600second deadline.')
  # Cancellation remains active during serialization and pending-file I/O.
  raw=receipt_bytes(success);reserve(len(raw));bounded_write(pending,raw)
  validate();deadline.check();c.check()
  signal=c.seal()
  need(signal is None,'cancellation pending at publication seal')
  deadline.check()
  os.replace(pending,final)
  ACCEPTED_RECEIPT=True
  return True
 except BaseException as exc:
  if ACCEPTED_RECEIPT:return True
  report.update(classification='inconclusive',exit_code=2,receipt_publication_failure=type(exc).__name__+': '+str(exc))
  terminal_stderr(exc)
  try:pending.unlink(missing_ok=True)
  except BaseException as cleanup:
   report['pending_cleanup_failure']=type(cleanup).__name__+': '+str(cleanup);terminal_stderr(cleanup)
  try:
   raw=receipt_bytes(report);reserve(len(raw));bounded_write(final,raw)
  except BaseException as persistence:terminal_stderr(persistence)
  return False

def execute(b,a,g,h,x,pins,p,started):
 deadline=h.SampledDeadline(g.snapshot,started,600)
 run=HERE/'execution';need(not run.exists(),'execution already exists');run.mkdir()
 report={'classification':'inconclusive','phases':[],'cases':[],'deadline_seconds_total':600,'source_head':HEAD,'driver_sha256':sha(__file__)}
 c=g.CancellationGuard(report);code=2
 def check():
  deadline.check();c.check();need(data_bytes(run)<=LIMIT,'aggregate experiment data exceeds512MiB');pinned()
 def monitor(*args,**kwargs):
  check()
  for log in run.rglob('*'):
   if log.suffix in ('.stdout','.stderr'):need(log.stat().st_size<=16*1024**2,'log exceeds16MiB')
  rows=deadline(*args,**kwargs);check();return rows
 g.snapshot=monitor
 def verify():
  check();need(enc(fresh(b,g))==enc(p),'current source closure drift')
 def receipt(path,value):
  check();size=len(json.dumps(value,indent=2).encode())+1
  need(data_bytes(run)+size<=LIMIT,'receipt exceeds data budget')
  need(shutil.disk_usage(g.DATA).free>=RESERVE+size+65536,'receipt write reserve unavailable')
  g.write_json(path,value);check()
 with g.GLOBAL_LOCK.open('a') as lock,c:
  try:
   c.install();h.install_interrupt(c);fcntl.flock(lock.fileno(),fcntl.LOCK_EX|fcntl.LOCK_NB)
   b.validate_environment(os.environ);monitor(report,prelaunch=True);verify()
   for name,q in cases(p):
    verify();r=run/name;r.mkdir();project=r/'project';project.mkdir()
    need(shutil.disk_usage(g.DATA).free>=RESERVE+LIMIT+sum(v['bytes'] for v in q['files'].values()),'insufficient extra prelaunch headroom')
    for n,(rel,v) in enumerate(q['files'].items()):
     if n%16==0:monitor(report,prelaunch=True)
     dest=project/rel;dest.parent.mkdir(parents=True,exist_ok=True)
     need(sha(v['origin'])==v['sha256'],'copy input drift');shutil.copyfile(v['origin'],dest)
    expected={k:v['sha256'] for k,v in q['files'].items()};g.inspect(project,expected,True)
    native=dict(os.environ,FOUNDRY_DYNAMIC_TEST_LINKING='false');configs={}
    for label,env,opts in [('config-default',os.environ,[]),('config-native',native,[]),('config-diagnostic',native,['--extra-output','storageLayout'])]:
     check();need(g.execute([pins['forge']['path'],'config','--json',*opts],project,env,r,label,report,c)==0,'config failed');configs[label]=x.load(r/(label+'.stdout'))
    b.validate_configs(configs,pins,x);check()
    result=g.execute(command(b,pins,project),project,native,r,'forge-test',report,c);check()
    # Runtime selects exactly one; AST verifier retains full38-function inventory.
    parsed=a.parse_native((r/'forge-test.stdout').read_text(),{SUITE:[TEST]},{ROOT:SUITE})
    failures=parsed['failures'];need(result==(1 if name=='proposal-M03' else 0),'unexpected native exit')
    if name=='proposal-M03':
     need(set(failures)=={SUITE+'.'+TEST},'wrong failure identity')
     reason=failures[SUITE+'.'+TEST]['reason']
     need(re.fullmatch(r'Error != expected error: InvalidPhase\(\) != NativeRequestNotTerminal\(1086400(?: \[1\.086e6\])?, 350000000000000000000(?: \[3\.5e20\])?\)',reason) is not None,'wrong exact-error mismatch')
    else:
     need(not failures,'unexpected selected failure')
     if name=='proposal':
      trace=(r/'forge-test.stdout').read_text()
      need('NativeRequestNotTerminal(1086400' in trace and 'setClaimFault(0)' in trace,'native guard/retry trace missing')
    compiled=b.verify_outputs(project,q,configs['config-diagnostic'],coverage=False,outdir=r/'native-out');check()
    g.inspect(project,expected,True);verify()
    report['cases'].append({'name':name,'native_exit':result,'selected_results':parsed,'compiled_identity':compiled,'native_output_snapshot':b.snapshot_native_outputs(r),'command':command(b,pins,project)})
    receipt(r/'case-result.json',report['cases'][-1])
   verify();monitor(report,prelaunch=True);check();code=0
  except BaseException as exc:
   c.defer();terminal_stderr(exc);report['error']=type(exc).__name__+': '+str(exc);code=2
  finally:
   groups=[]
   for phase in report['phases']:
    if phase.get('started'):
     try:os.killpg(phase['process_group'],0)
     except ProcessLookupError:continue
     except OSError:pass
     groups.append(phase['process_group'])
   def terminal_validate():
    deadline.check();pinned();need(enc(fresh(b,g))==enc(p),'final source drift')
    for row in report['cases']:b.verify_native_outputs(run/row['name'],row['native_output_snapshot']);deadline.check()
    need(data_bytes(run)<=LIMIT,'terminal data cap')
    monitor(report,prelaunch=True)
    # Re-probe actual owned groups after pending write, not only before it.
    for phase in report['phases']:
     if phase.get('started'):
      try:os.killpg(phase['process_group'],0)
      except ProcessLookupError:continue
      raise ValueError('owned process group remains at publication')
    deadline.check();c.check();need(c.pending is None,'cancellation pending during publication')
   def terminal_reserve(size):
    need(data_bytes(run)+size<=LIMIT,'terminal receipt exceeds sampled data budget')
    need(shutil.disk_usage(g.DATA).free>=RESERVE+size+65536,'terminal receipt write reserve unavailable')
   report.update(classification='inconclusive',exit_code=2,elapsed_seconds=time.monotonic()-started,
    owned_groups_confirmed_gone=not groups,unresolved_groups=groups,
    terminal_cancellation_cutoff_sealed=False,cancellation_signal_count=c.received_count,cancellation_signals=list(c.received))
   ready=code==0 and not groups and c.pending is None
   code=0 if publish_result(run,report,c,deadline,terminal_validate,terminal_reserve,ready) else 2
 return code

def main():
 started=time.monotonic()
 ap=argparse.ArgumentParser();ap.add_argument('--prepare',action='store_true');ap.add_argument('--execute',action='store_true');ap.add_argument('--manifest-sha256');args=ap.parse_args()
 need(sys.flags.isolated and sys.flags.no_site and sys.dont_write_bytecode,'use -I -S -B')
 need(args.prepare!=args.execute,'choose prepare or execute')
 if args.execute:need(sha(HERE/'MANIFEST.json')==args.manifest_sha256,'parent manifest pin required')
 b,a,g,h,x,pins=modules();p=fresh(b,g)
 if args.prepare:
  (HERE/'FRESH_PLAN.json').write_text(json.dumps(p,sort_keys=True,indent=2)+'\n');print('recursive closure prepared; native NOT RUN');return 0
 need(enc(read(HERE/'FRESH_PLAN.json'))==enc(p),'fresh plan differs')
 return execute(b,a,g,h,x,pins,p,started)
if __name__=='__main__':
 try:sys.exit(main())
 except BaseException as exc:
  if isinstance(exc,SystemExit):raise
  if ACCEPTED_RECEIPT:sys.exit(0)
  terminal_stderr(exc);sys.exit(2)
