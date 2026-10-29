#!/usr/bin/env python3
"""Prepare-only by default. Explicit execution checks one committed source snapshot."""
import argparse,hashlib,json,os,pathlib,stat,subprocess,sys,tarfile,uuid,io,fcntl,importlib.util,time,selectors
PLAN=pathlib.Path('/private/tmp/pinned-machine-review-PLAN-V3.json')
PLAN_SHA='f8ff79cfb2a9d854e2fb8da4e50b97b4bf541c282dcd49709440dd37393c46ad'
FLOOR=1610612736

def inspect(p,installed_git=False):
 p=pathlib.Path(p)
 if not p.is_absolute():raise ValueError('absolute path required')
 for q in reversed([p,*p.parents]):
  s=q.lstat()
  if stat.S_ISLNK(s.st_mode):raise ValueError('symlink '+str(q))
 s=p.stat()
 if installed_git:
  if str(p)!='/usr/bin/git' or s.st_mode!=0o100755 or s.st_size!=119008 or s.st_nlink!=77:raise ValueError('installed Git role/metadata differs')
 elif not stat.S_ISREG(s.st_mode) or s.st_nlink!=1:raise ValueError('regular single-link file required')
 b=p.read_bytes();after=p.stat();identity=lambda s:[s.st_dev,s.st_ino,s.st_size,s.st_mtime_ns,s.st_ctime_ns,s.st_nlink]
 if identity(s)!=identity(after) or s.st_mode!=after.st_mode:raise ValueError('changed during read')
 if installed_git and hashlib.sha256(b).hexdigest()!='ff99dc588a41939618815b1c65ea0f3a95a22f1867e7c5d648c5e70ffa6036d1':raise ValueError('installed Git exact hash differs')
 return dict(bytes=len(b),sha256=hashlib.sha256(b).hexdigest(),identity=identity(s)),b

def pinned(e):
 m,b=inspect(e['path'])
 if m['bytes']!=e['bytes'] or m['sha256']!=e['sha256']:raise ValueError('input pin differs '+e['path'])
 return m

def measurement():
 ap=argparse.ArgumentParser();ap.add_argument('--measure',action='store_true');ap.add_argument('--token');ap.add_argument('--owner');a=ap.parse_args();a.execute=a.measure
 pm,pb=inspect(PLAN)
 if pm['sha256']!=PLAN_SHA:raise ValueError('plan differs')
 p=json.loads(pb);inputs=p['canonical_inputs']+p['retained_logs'];before={e['path']:pinned(e) for e in inputs}
 if not a.execute:print(json.dumps(dict(preview=True,plan_sha256=PLAN_SHA,commit=p['commit'],source_payload_cap=p['source_payload_cap'],archive_cap=p['archive_cap'],logs_pending=p['logs_pending'])));return 0
 owned_bound=p['source_allocated_bytes']+16*p['phase_stream_cap']+4*p['result_cap']+4*p['listing_cap']+4*1048576+sum(((e['bytes']+4095)//4096)*8192 for e in inputs)
 if owned_bound>p['output_reserve_bytes']:raise ValueError('total output bound exceeds accepted reserve')
 if p['logs_pending']:raise ValueError('exact terminal parent logs must be pinned before execution')
 dest=pathlib.Path(p['destination'])
 if os.path.lexists(dest):raise ValueError('model-review destination already exists')
 for q in [dest.parent,*dest.parent.parents]:
  if q.is_symlink() or not q.is_dir():raise ValueError('unsafe destination ancestor')
 v=os.statvfs('/System/Volumes/Data'); reserve=p['output_reserve_bytes']
 if v.f_bavail*v.f_frsize<FLOOR+reserve:raise ValueError('disk floor plus snapshot reserve unavailable')
 root=pathlib.Path('/private/tmp/pinned-machine-review-'+uuid.uuid4().hex);root.mkdir();snapshot=root/'source';snapshot.mkdir()
 record=dict(complete=False,scope='static source conformance only; app unchecked; no runtime proof',commit=p['commit'],plan_sha256=PLAN_SHA,active_branch_check='FAIL: existing 78 errors, not superseded by pinned-source result',commands=[],source_blobs=[],inputs_before=before)
 def save():
  data=(json.dumps(record,sort_keys=True,indent=2)+'\n').encode()
  if len(data)>p['result_cap']:raise ValueError('measurement receipt cap')
  (root/'result.json').write_bytes(data)
 def run(argv,label):
  record['commands'].append(dict(argv=argv,cwd=p['repository']));save()
  cmd_env={k:v for k,v in os.environ.items() if k not in ('STATE_MACHINE_ROOT','STATE_MACHINE_REG','PYTHONPATH','PYTHONHOME')}
  proc=subprocess.Popen(argv,cwd=p['repository'],stdout=subprocess.PIPE,stderr=subprocess.PIPE,env=cmd_env)
  streams={proc.stdout:open(root/(label+'.stdout'),'xb'),proc.stderr:open(root/(label+'.stderr'),'xb')};counts={f:0 for f in streams};sel=selectors.DefaultSelector();began=time.monotonic()
  for f in streams:sel.register(f,selectors.EVENT_READ)
  try:
   while sel.get_map():
    if time.monotonic()-began>120:raise ValueError('phase timeout')
    for key,_ in sel.select(0.2):
     b=os.read(key.fileobj.fileno(),65536)
     if not b:sel.unregister(key.fileobj);continue
     counts[key.fileobj]+=len(b)
     if counts[key.fileobj]>p['phase_stream_cap']:raise ValueError('phase log cap')
     streams[key.fileobj].write(b)
   rc=proc.wait(timeout=5)
  finally:
   if proc.poll() is None:proc.kill();proc.wait()
   for f in streams.values():f.close()
   sel.close()
  record['commands'][-1]['exit']=rc;save();return rc
 try:
  git='/usr/bin/git';run([git,'--version'],'git-version');run([sys.executable,'-I','-S','-B','--version'],'python-version')
  cmd=[git,'-C',p['repository'],'ls-tree','-rz',p['commit'],'--',*p['archive_paths']]
  listing=subprocess.check_output(cmd)
  if len(listing)>p['listing_cap']:raise ValueError('listing cap')
  (root/'git-ls-tree.raw').write_bytes(listing);record['commands'].append(dict(argv=cmd,exit=0))
  expected={}
  for row in listing.split(b'\0'):
   if not row:continue
   meta,name=row.split(b'\t',1);mode,kind,blob=meta.decode().split();name=name.decode()
   if mode not in ('100644','100755') or kind!='blob':raise ValueError('non-regular Git source')
   expected[name]=(mode,blob)
  if not expected or len(expected)>p['member_cap']:raise ValueError('source count cap')
  if expected!={name:(e['mode'],e['blob']) for name,e in p['source_tree'].items()}:raise ValueError('frozen tree differs')
  cmd=[git,'-C',p['repository'],'archive','--format=tar',p['commit'],'--',*p['archive_paths']];record['commands'].append(dict(argv=cmd));save()
  archive=io.BytesIO()
  proc=subprocess.Popen(cmd,stdout=subprocess.PIPE,stderr=subprocess.PIPE);sel=selectors.DefaultSelector();sel.register(proc.stdout,selectors.EVENT_READ);sel.register(proc.stderr,selectors.EVENT_READ);total=0;errtotal=0;began=time.monotonic()
  with (root/'archive.stderr').open('xb') as err:
   try:
    while sel.get_map():
     if time.monotonic()-began>120:raise ValueError('archive timeout')
     for key,_ in sel.select(0.2):
      b=os.read(key.fileobj.fileno(),65536)
      if not b:sel.unregister(key.fileobj);continue
      if key.fileobj is proc.stdout:
       total+=len(b)
       if total>p['archive_cap']:raise ValueError('archive byte cap')
       archive.write(b)
      else:
       errtotal+=len(b)
       if errtotal>p['phase_stream_cap']:raise ValueError('archive stderr cap')
       err.write(b)
    rc=proc.wait(timeout=5)
    if rc:raise ValueError('git archive failed '+str(rc))
   finally:
    if proc.poll() is None:proc.kill();proc.wait()
    sel.close()
  record['commands'][-1]['exit']=rc;seen=set();payload=0;count=0
  archive.seek(0)
  with tarfile.open(fileobj=archive,mode='r:') as tf:
   if set(tf.pax_headers)-{'comment'} or tf.pax_headers.get('comment',p['commit'])!=p['commit']:raise ValueError('unexpected Git global metadata')
   for m in tf:
    count+=1
    if count>p['member_cap']:raise ValueError('tar member cap')
    name=m.name.rstrip('/') if m.isdir() else m.name;rel=pathlib.PurePosixPath(name)
    if rel.is_absolute() or '..' in rel.parts or str(rel)!=name or '\\' in name:raise ValueError('unsafe tar name')
    if not any(name==x or name.startswith(x+'/') or x.startswith(name+'/') for x in p['archive_paths']):raise ValueError('unselected archive path')
    if m.isdir():continue
    if m.type!=tarfile.REGTYPE or name not in expected or name in seen:raise ValueError('unexpected/nonregular/duplicate member')
    if set(m.pax_headers)-{'comment','path'} or ('path' in m.pax_headers and m.pax_headers['path']!=name):raise ValueError('unsafe tar metadata')
    if m.size!=p['source_tree'][name]['bytes']:raise ValueError('frozen Git file size differs')
    payload+=m.size
    if payload>p['source_payload_cap']:raise ValueError('source byte cap')
    b=tf.extractfile(m).read();mode,blob=expected[name]
    if len(b)!=m.size or hashlib.sha1(b'blob '+str(len(b)).encode()+b'\0'+b).hexdigest()!=blob:raise ValueError('Git blob mismatch')
    f=snapshot/name;f.parent.mkdir(parents=True,exist_ok=True)
    with f.open('xb') as o:o.write(b)
    f.chmod(int(mode[-3:],8));seen.add(name);record['source_blobs'].append(dict(path=name,blob=blob,sha256=hashlib.sha256(b).hexdigest(),bytes=len(b),mode=mode))
  if seen!=set(expected):raise ValueError('missing source member')
  checker=next(e['path'] for e in p['canonical_inputs'] if e['path'].endswith('/machine.py'))
  rc=run([sys.executable,'-I','-S','-B',checker,'check','--solidity',str(snapshot)],'pinned-canonical-check');record['pinned_source_check_exit']=rc
  for e in inputs:
   if pinned(e)!=before[e['path']]:raise ValueError('original input conservation failed')
  for e in record['source_blobs']:
   m,_=inspect(snapshot/e['path'])
   if m['sha256']!=e['sha256'] or m['bytes']!=e['bytes']:raise ValueError('snapshot conservation failed')
  record.update(complete=True,inputs_conserved=True,source_payload_bytes=payload,archive_sha256=hashlib.sha256(archive.getbuffer()).hexdigest());save()
  record['active_check_exits']=p['active_check_exits'];save()
  # Fixed sources + bounded logs/listing/receipts/copies have a frozen upper bound.
  owned_bound=p['source_allocated_bytes']+16*p['phase_stream_cap']+4*p['result_cap']+4*p['listing_cap']+4*1048576+sum(((e['bytes']+4095)//4096)*8192 for e in inputs)
  if owned_bound>p['output_reserve_bytes']:raise ValueError('total output bound exceeds accepted reserve')
  dest.mkdir()
  for e in p['retained_logs']:
   out=dest/e['destination'];out.parent.mkdir(parents=True,exist_ok=True);_,b=inspect(e['path'])
   with out.open('xb') as f:f.write(b)
  for f in sorted(root.iterdir()):
   if f.is_file() and f.name!='source.tar':
    with (dest/f.name).open('xb') as o:o.write(f.read_bytes())
  for e in inputs:
   if pinned(e)!=before[e['path']]:raise ValueError('original conservation after copy failed')
  print(json.dumps(dict(result=str(root/'result.json'),result_sha256=inspect(root/'result.json')[0]['sha256'],destination=str(dest),pinned_source_check_exit=rc,app_checked=False,runtime_proof=False)));return rc
 except BaseException as e:record['error']=repr(e);save();raise


PYTHON=pathlib.Path('/opt/homebrew/Cellar/python@3.14/3.14.7/Frameworks/Python.framework/Versions/3.14/bin/python3.14')
GUARD=pathlib.Path('/private/tmp/carry-l6-replay-restore-20261028-d12e7e05b16645c9a9e88c4e1778215e/pins/guard.py')
DEADLINE=GUARD.with_name('helper.py')
IDLE=pathlib.Path('/private/tmp/carry-owned-archived-ir-cleanup.py')
TOOL_PINS={str(PYTHON):'f245e89c269b4f4b92efced9c0ef59677a12467c62b9aa370151fdb12938adb6',str(GUARD):'07915a155e307eb47fa796264f52ee8f35d490f156832fad150eeae293a37b89',str(DEADLINE):'68dd3b6f654615563dc3c9c113ca6354340766ef1caf9192898e88bc6cc7a9de',str(IDLE):'7b9001ef44a17fc489ebfb748ed907a3720030137702c3ccd239435ecf0ad364','/bin/ps':'5c4fc5869083424097c3593818d465f92eae080ea976acf026a30e7a960174cd','/usr/bin/memory_pressure':'802128d306c957a2ee2f9b87d33cd131162f82d7c7059fb809b7493c4d98fd0c','/usr/sbin/sysctl':'7c163310feced0fae2cc225e96cb98fb57528b62f5eeccbfde4100275b61baca'}
TOOL_PINS['/usr/bin/git']='ff99dc588a41939618815b1c65ea0f3a95a22f1867e7c5d648c5e70ffa6036d1'
def load(p,pin,name):
 if inspect(p)[0]['sha256']!=pin:raise ValueError('module pin differs')
 spec=importlib.util.spec_from_file_location(name,p);m=importlib.util.module_from_spec(spec);spec.loader.exec_module(m);return m

def checks():
 if pathlib.Path(sys.executable).resolve()!=PYTHON or not sys.flags.isolated or not sys.flags.no_site or not sys.dont_write_bytecode:raise ValueError('use pinned Python -I -S -B')
 out={}
 for name,pin in TOOL_PINS.items():
  m,_=inspect(name,installed_git=(name=='/usr/bin/git'))
  if m['sha256']!=pin:raise ValueError('tool pin differs '+name)
  out[name]=m
 m,b=inspect(PLAN)
 if m['sha256']!=PLAN_SHA:raise ValueError('plan pin differs')
 out[str(PLAN)]=m;p=json.loads(b)
 for e in p['canonical_inputs']+p['retained_logs']:out[e['path']]=pinned(e)
 out[str(pathlib.Path(__file__).resolve())]=inspect(pathlib.Path(__file__).resolve())[0]
 return out,p

def main():
 if '--measure' in sys.argv:
  i=sys.argv.index('--owner');owner=pathlib.Path(sys.argv[i+1]);launch=json.loads((owner/'launch.json').read_bytes());token=sys.argv[sys.argv.index('--token')+1]
  if launch['token']!=token or launch['parent_pid']!=os.getppid() or launch['runner_sha256']!=inspect(__file__)[0]['sha256']:raise ValueError('worker authorization differs')
  checks();fd=os.open('/private/tmp/carry-foundry-global.lock',os.O_CREAT|os.O_RDWR|os.O_NOFOLLOW,0o600)
  if not stat.S_ISREG(os.fstat(fd).st_mode) or os.fstat(fd).st_nlink!=1:raise ValueError('unsafe mutex')
  fcntl.flock(fd,fcntl.LOCK_EX|fcntl.LOCK_NB);load(IDLE,TOOL_PINS[str(IDLE)],'machine_idle').idle()
  return measurement()
 ap=argparse.ArgumentParser();ap.add_argument('--execute',action='store_true');a=ap.parse_args()
 if not a.execute:
  print(json.dumps(dict(prepared=True,plan_sha256=PLAN_SHA,source_cap=33554432,archive_memory_cap=41943040,output_reserve=34603008,deadline_seconds=600,app_checked=False,runtime_proof=False)));return 0
 before,p=checks();guard=load(GUARD,TOOL_PINS[str(GUARD)],'machine_guard');original_write=guard.write_json
 def bounded_write(path,value):
  if len(json.dumps(value,sort_keys=True).encode())>p['result_cap']:raise ValueError('supervisor receipt cap')
  return original_write(path,value)
 guard.write_json=bounded_write
 deadline=load(DEADLINE,TOOL_PINS[str(DEADLINE)],'machine_deadline');owner=pathlib.Path('/private/tmp/pinned-machine-review-supervisor-'+uuid.uuid4().hex);owner.mkdir();started=time.monotonic();code=2
 report=dict(phases=[],classification='inconclusive',resource_abort=False,timed_out=False,deadline_seconds=600,additional_output_reserve_bytes=p['output_reserve_bytes'],pins_before=before,active_canonical_check_exit=1,active_source_mirror_check_exit=1,app_checked=False,runtime_proof=False)
 guard.snapshot=deadline.SampledDeadline(guard.snapshot,started);cancellation=guard.CancellationGuard(report)
 with cancellation:
  try:
   cancellation.install();deadline.install_interrupt(cancellation);guard.snapshot(report,prelaunch=True)
   if __import__('shutil').disk_usage(guard.DATA).free-p['output_reserve_bytes']<guard.DISK_FLOOR:raise ValueError('source snapshot reserve insufficient')
   token=uuid.uuid4().hex;guard.write_json(owner/'launch.json',dict(token=token,parent_pid=os.getpid(),runner_sha256=before[str(pathlib.Path(__file__).resolve())]['sha256']))
   command=[str(PYTHON),'-I','-S','-B',str(pathlib.Path(__file__).resolve()),'--measure','--owner',str(owner),'--token',token];report['command']=command
   status=guard.execute(command,owner,dict(os.environ),owner,'measurement',report,cancellation);report['measurement_exit_code']=status
   lines=(owner/'measurement.stdout').read_text().splitlines()
   if not lines:raise ValueError('missing terminal measurement record')
   result=json.loads(lines[-1]);raw=json.loads(pathlib.Path(result['result']).read_bytes())
   if raw.get('complete') is not True or raw.get('inputs_conserved') is not True or type(raw.get('pinned_source_check_exit')) is not int or status!=raw['pinned_source_check_exit']:raise ValueError('measurement incomplete')
   report.update(measurement_result=result,classification='static-measurement-complete-conformance-status-recorded-separately',pinned_source_check_exit=raw['pinned_source_check_exit']);guard.snapshot(report,prelaunch=True);cancellation.check();code=0
  except guard.Cancelled as exc:cancellation.defer();code=128+exc.signum;report['error']=str(exc)
  except BaseException as exc:
   code=124 if isinstance(exc,deadline.SymbolicTimeout) else (86 if isinstance(exc,guard.ResourceAbort) else 2);report.update(error=repr(exc),resource_abort=isinstance(exc,guard.ResourceAbort),timed_out=isinstance(exc,deadline.SymbolicTimeout),classification='inconclusive')
  finally:
   try:
    if checks()[0]!=before:raise ValueError('input conservation failed')
    report['inputs_conserved']=True
   except BaseException as exc:report.update(identity_error=repr(exc),classification='inconclusive');code=2
   groups=[]
   for row in report['phases']:
    if row.get('started'):
     try:os.killpg(row['process_group'],0)
     except ProcessLookupError:continue
     except OSError:pass
     groups.append(row['process_group'])
   report['owned_groups_confirmed_gone']=not groups;pending=cancellation.pending if groups else cancellation.seal()
   if groups or pending is not None:code=128+pending if pending is not None else 2;report.update(classification='inconclusive',cleanup_unresolved_groups=groups)
   report.update(exit_code=code,elapsed_seconds=time.monotonic()-started,terminal_cancellation_cutoff_sealed=cancellation.sealed,cancellation_signal_count=cancellation.received_count,cancellation_signals=list(cancellation.received));guard.write_json(owner/'result.json',report)
   if code==0:
    supervision=pathlib.Path(p['destination'])/'supervision';supervision.mkdir()
    for f in sorted(owner.iterdir()):
     if f.is_file():
      _,b=inspect(f)
      with (supervision/f.name).open('xb') as o:o.write(b)
    for src,name in [(PLAN,'PLAN.json'),(pathlib.Path(__file__).resolve(),'runner.py')]:
     _,b=inspect(src)
     with (supervision/name).open('xb') as o:o.write(b)

 print(json.dumps(dict(supervisor_result=str(owner/'result.json'),exit_code=code)));return code
if __name__=='__main__':sys.exit(main())
