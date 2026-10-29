#!/usr/bin/env python3
"""Exact archived owned-output cleanup. Preview default. Root reviews before --apply."""
import argparse,fcntl,hashlib,importlib.util,json,os,pathlib,stat,sys,time,uuid,subprocess
PLAN=pathlib.Path('/private/tmp/fbdb-archived-output-cleanup-PLAN.json')
PLAN_SHA='529d0d02e5c4e82ddf207bc6af40aec33ff65c203d284e9ecffb52e4698e800d'
SELF=pathlib.Path(__file__).resolve()
GUARD=pathlib.Path('/private/tmp/carry-l6-replay-restore-20261028-d12e7e05b16645c9a9e88c4e1778215e/pins/guard.py');DEADLINE=GUARD.with_name('helper.py');IDLE=pathlib.Path('/private/tmp/carry-owned-archived-ir-cleanup.py')
PYTHON=pathlib.Path('/opt/homebrew/Cellar/python@3.14/3.14.7/Frameworks/Python.framework/Versions/3.14/bin/python3.14')
PINS={str(GUARD):'07915a155e307eb47fa796264f52ee8f35d490f156832fad150eeae293a37b89',str(DEADLINE):'68dd3b6f654615563dc3c9c113ca6354340766ef1caf9192898e88bc6cc7a9de',str(IDLE):'7b9001ef44a17fc489ebfb748ed907a3720030137702c3ccd239435ecf0ad364',str(PYTHON):'f245e89c269b4f4b92efced9c0ef59677a12467c62b9aa370151fdb12938adb6','/bin/ps':'5c4fc5869083424097c3593818d465f92eae080ea976acf026a30e7a960174cd','/usr/bin/memory_pressure':'802128d306c957a2ee2f9b87d33cd131162f82d7c7059fb809b7493c4d98fd0c','/usr/sbin/sysctl':'7c163310feced0fae2cc225e96cb98fb57528b62f5eeccbfde4100275b61baca'}
def need(ok,msg):
 if not ok:raise ValueError(msg)
def identity(s):return [s.st_dev,s.st_ino,s.st_mode,s.st_size,s.st_mtime_ns,s.st_ctime_ns,s.st_nlink]
def read(path):
 p=pathlib.Path(path)
 for q in [p,*p.parents]:need(not q.is_symlink(),'symlink '+str(q))
 s=p.stat();need(stat.S_ISREG(s.st_mode) and s.st_nlink==1,'nonregular or multiply linked '+str(p));b=p.read_bytes();need(identity(s)==identity(p.stat()),'file changed while read')
 return dict(bytes=len(b),sha256=hashlib.sha256(b).hexdigest(),identity=identity(s)),b
def pin(e):
 m,_=read(e['path']);need(m['bytes']==e['bytes'] and m['sha256']==e['sha256'],'file pin differs '+e['path']);return m

def load(path,sha,name):
 need(read(path)[0]['sha256']==sha,'module pin differs');s=importlib.util.spec_from_file_location(name,path);m=importlib.util.module_from_spec(s);s.loader.exec_module(m);return m

def files(root):
 root=pathlib.Path(root);need(root.is_dir() and not any(p.is_symlink() for p in [root,*root.parents]),'unsafe root');result=set()
 for p in root.rglob('*'):
  need(not p.is_symlink(),'symlink in owned tree')
  if p.is_file():result.add(str(p))
  else:need(p.is_dir(),'unexpected nonregular owned entry')
 return result

def authenticated_plan():
 metadata,raw=read(PLAN);need(metadata['sha256']==PLAN_SHA,'plan pin differs');return json.loads(raw)

def prepared():
 p=authenticated_plan()
 for name,h in PINS.items():need(read(name)[0]['sha256']==h,'tool pin differs')
 need(pathlib.Path(sys.executable).resolve()==PYTHON and sys.flags.isolated and sys.flags.no_site and sys.dont_write_bytecode,'use pinned Python -I -S -B')
 need(len(p['selected'])==71 and len(p['temporary_packet_files'])==16,'exact selection counts')
 return p

def no_references(p):
 need(p['temporary_packet_dependency_review_complete'] is True and len(p['dependency_pins'])>=1,'current dependency review not frozen; temporary packet deletion forbidden')
 roots=[p['temporary_packet_root'],p['out_root']]
 def strings(x):
  if isinstance(x,str):yield x
  elif isinstance(x,dict):
   for k,v in x.items():yield from strings(k);yield from strings(v)
  elif isinstance(x,list):
   for v in x:yield from strings(v)
 for e in p['dependency_pins']:
  pin(e);_,b=read(e['path']);need(not any(root.encode() in b for root in roots),'dependency raw reference to deletion namespace')
  if e['path'].endswith('.json'):need(not any(root in s for root in roots for s in strings(json.loads(b))),'dependency JSON reference to deletion namespace')

def consumer_reason(command,p):
 # Conservative visible-command classifier only; this cannot exclude arbitrary readers.
 aliases=[]
 for root in (p['fbdb_root'],p['temporary_packet_root']):
  aliases.extend([root,root.replace('/private/tmp/','/tmp/',1)])
 if any(root in command for root in aliases):return 'owned cleanup namespace'
 readers=('verify_packet.py','test_verify_packet.py','verify_binding_review_packet.py','test_verify_binding_review_packet.py','assemble_binding_review_packet.py','run_binding_review_publication.py')
 if any(name in command for name in readers):return 'known packet-reader entrypoint'
 return None

def visible_consumers(p):
 proc=subprocess.Popen(['/bin/ps','-axo','pid=,args='],stdout=subprocess.PIPE,stderr=subprocess.DEVNULL)
 try:
  data=proc.stdout.read(4*1024**2+1);need(len(data)<=4*1024**2,'bounded process inventory exceeded');need(proc.wait(timeout=10)==0,'process inventory failed');raw=data.decode('utf-8',errors='strict')
 finally:
  if proc.poll() is None:proc.kill();proc.wait()
 for line in raw.splitlines():
  fields=line.strip().split(None,1)
  if len(fields)!=2:continue
  pid=int(fields[0])
  if pid==os.getpid():continue
  reason=consumer_reason(fields[1],p);need(reason is None,'visible live consumer pid '+str(pid)+': '+str(reason))

def atomic_receipt(path,value,initial=False):
 path=pathlib.Path(path);parent=path.parent
 need(path.name=='deletion-receipt.json' and parent.is_dir() and not any(q.is_symlink() for q in [parent,*parent.parents]),'unsafe owned journal path')
 if initial:need(not os.path.lexists(path),'receipt already exists')
 else:read(path)
 payload=(json.dumps(value,sort_keys=True,indent=2,allow_nan=False)+'\n').encode();need(len(payload)<=1024**2,'journal size cap')
 temporary=parent/('.deletion-receipt-write-'+uuid.uuid4().hex+'.json');fd=os.open(temporary,os.O_WRONLY|os.O_CREAT|os.O_EXCL|os.O_NOFOLLOW,0o600)
 try:
  offset=0
  while offset<len(payload):
   written=os.write(fd,payload[offset:]);need(written>0,'short receipt write');offset+=written
  os.fsync(fd)
 finally:os.close(fd)
 # The temporary is fully fsynced before replacement; interruption preserves the old journal.
 os.replace(temporary,path)
 directory_fd=os.open(parent,os.O_RDONLY|os.O_DIRECTORY|os.O_NOFOLLOW)
 try:os.fsync(directory_fd)
 finally:os.close(directory_fd)

def journaled_unlink(receipt_path,receipt,row,expected):
 receipt['pending']=row;atomic_receipt(receipt_path,receipt)
 need(pin(row)==expected,'last identity differs');need(identity(pathlib.Path(row['path']).lstat())==expected['identity'],'last lstat differs');os.unlink(row['path'])
 receipt['removed'].append(row);receipt['pending']=None;atomic_receipt(receipt_path,receipt)

def installed_git():
 path=pathlib.Path('/usr/bin/git');s=path.stat();need(not any(q.is_symlink() for q in [path,*path.parents]) and s.st_mode==0o100755 and s.st_nlink==77 and s.st_size==119008,'installed Git launcher metadata differs')
 need(hashlib.sha256(path.read_bytes()).hexdigest()=='ff99dc588a41939618815b1c65ea0f3a95a22f1867e7c5d648c5e70ffa6036d1','installed Git hash differs');need(identity(s)==identity(path.stat()),'installed Git changed');return identity(s)

def worker(args,p):
 run=args.worker;launch=json.loads((run/'launch.json').read_bytes());need(launch['token']==args.token and launch['parent_pid']==os.getppid() and launch['runner_sha256']==read(SELF)[0]['sha256'],'worker authorization differs')
 lock=os.open('/private/tmp/carry-foundry-global.lock',os.O_CREAT|os.O_RDWR|os.O_NOFOLLOW,0o600);need(stat.S_ISREG(os.fstat(lock).st_mode) and os.fstat(lock).st_nlink==1,'unsafe mutex');fcntl.flock(lock,fcntl.LOCK_EX|fcntl.LOCK_NB)
 helper=load(IDLE,PINS[str(IDLE)],'cleanup_idle');helper.idle();chosen=p['selected']+(p['temporary_packet_files'] if args.include_temp_packet else [])
 no_references(p)
 dependencies_before={e['path']:pin(e) for e in p['dependency_pins']}
 git_before=installed_git()
 before={e['path']:pin(e) for e in p['preserved']+p['selected']+p['temporary_packet_files']};published={}
 for e in p['temporary_packet_files']:
  dst=dict(path=e['restore_path'],bytes=e['bytes'],sha256=e['sha256']);published[dst['path']]=pin(dst)
  _,b=read(dst['path']);committed=subprocess.check_output(['/usr/bin/git','-C',p['published_repository'],'cat-file','blob',e['git_commit']+':'+e['git_path']],timeout=30);need(committed==b,'committed Git packet bytes differ');need(hashlib.sha1(b'blob '+str(len(b)).encode()+b'\0'+b).hexdigest()==e['git_blob'],'committed packet blob differs')
 need(files(p['fbdb_root'])=={e['path'] for e in p['preserved']+p['selected']},'fbdb file set differs');need(files(p['temporary_packet_root'])=={e['path'] for e in p['temporary_packet_files']},'temporary packet file set differs')
 pin(p['published_manifest']);pin(p['published_verifier']);verifier=load(p['published_verifier']['path'],p['published_verifier']['sha256'],'archive_cleanup_verifier')
 def archive_proof():
  arc=p['archive'];data=verifier.read_archive(pathlib.Path(p['published_packet_root'])/arc['path'],arc['sha256'],arc['members'])
  for e in p['selected']:need(data.hashes[e['member']]==e['sha256'],'selected archive proof differs')
  del data
 archive_proof()
 if args.include_temp_packet:
  facts=verifier.verify(pathlib.Path(p['published_packet_root']),p['published_manifest']['sha256']);need(type(facts) is dict,'full published manifest proof absent')
 receipt=dict(complete=False,plan_sha256=PLAN_SHA,selected_count=len(chosen),removed=[],disk_free_before=helper.disk(),preserved_before_count=len(p['preserved']),restoration='Each deleted compiler member is in published content archive; duplicate packet files restore from exact committed repo packet paths. No directories are removed.')
 receipt_path=run/'deletion-receipt.json';receipt['pending']=None
 try:
  atomic_receipt(receipt_path,receipt,initial=True)
  # Revalidate every selected/preserved/copied dependency before ANY deletion.
  for e in p['preserved']+p['selected']+p['temporary_packet_files']:need(pin(e)==before[e['path']],'pre-unlink source identity differs')
  no_references(p)
  for e in p['temporary_packet_files']:need(pin(dict(path=e['restore_path'],bytes=e['bytes'],sha256=e['sha256']))==published[e['restore_path']],'published restoration identity differs')
  for e in p['dependency_pins']:need(pin(e)==dependencies_before[e['path']],'current dependency identity changed before deletion')
  need(installed_git()==git_before,'Git identity changed before deletion')
  helper.idle();archive_proof();helper.idle();visible_consumers(p)
  for e in chosen:
   journaled_unlink(receipt_path,receipt,e,before[e['path']])
  need(files(p['fbdb_root'])=={e['path'] for e in p['preserved']},'preserved fbdb file set differs')
  for e in p['preserved']:need(pin(e)==before[e['path']],'preserved input changed')
  for e in p['temporary_packet_files']:need(pin(dict(path=e['restore_path'],bytes=e['bytes'],sha256=e['sha256']))==published[e['restore_path']],'restoration packet changed')
  if args.include_temp_packet:need(not files(p['temporary_packet_root']),'temporary packet files remain');no_references(p)
  else:
   for e in p['temporary_packet_files']:need(pin(e)==before[e['path']],'unselected temporary packet changed')
  need(installed_git()==git_before,'installed Git identity changed')
  for e in p['dependency_pins']:need(pin(e)==dependencies_before[e['path']],'current dependency changed')
  prepared();need(read(SELF)[0]['sha256']==launch['runner_sha256'],'cleanup runner changed')
  receipt.update(complete=True,disk_free_after=helper.disk(),preserved_conserved=True,published_restoration_conserved=True);atomic_receipt(receipt_path,receipt)
 except BaseException as exc:receipt.update(error=repr(exc),disk_free_after=helper.disk());atomic_receipt(receipt_path,receipt);raise
 finally:os.close(lock)
 print(json.dumps(dict(deletion_receipt=str(run/'deletion-receipt.json'),sha256=read(run/'deletion-receipt.json')[0]['sha256'],removed=len(chosen))));return 0

def main():
 ap=argparse.ArgumentParser();ap.add_argument('--apply',action='store_true');ap.add_argument('--include-temp-packet',action='store_true');ap.add_argument('--worker',type=pathlib.Path);ap.add_argument('--token');args=ap.parse_args();p=prepared()
 if args.worker:return worker(args,p)
 if not args.apply:print(json.dumps(dict(preview=True,compiler_files=71,temporary_packet_files=16,combined_allocated_estimate=p['allocated_bytes'],temporary_packet_dependency_review_complete=p['temporary_packet_dependency_review_complete'],plan_sha256=PLAN_SHA)));return 0
 no_references(p)
 guard=load(GUARD,PINS[str(GUARD)],'cleanup_guard');deadline=load(DEADLINE,PINS[str(DEADLINE)],'cleanup_deadline');run=pathlib.Path('/private/tmp/archived-fbdb-cleanup-'+uuid.uuid4().hex);run.mkdir();started=time.monotonic();code=2
 report=dict(phases=[],classification='inconclusive',resource_abort=False,timed_out=False,deadline_seconds=600,runner_sha256=read(SELF)[0]['sha256'],plan_sha256=PLAN_SHA)
 guard.snapshot=deadline.SampledDeadline(guard.snapshot,started);cancellation=guard.CancellationGuard(report)
 with cancellation:
  try:
   cancellation.install();deadline.install_interrupt(cancellation);guard.snapshot(report,prelaunch=True);token=uuid.uuid4().hex;guard.write_json(run/'launch.json',dict(token=token,parent_pid=os.getpid(),runner_sha256=read(SELF)[0]['sha256']))
   command=[str(PYTHON),'-I','-S','-B',str(SELF),'--worker',str(run),'--token',token]+(['--include-temp-packet'] if args.include_temp_packet else []);status=guard.execute(command,run,dict(os.environ),run,'cleanup-worker',report,cancellation);need(type(status) is int and status==0,'cleanup worker failed');receipt=json.loads((run/'deletion-receipt.json').read_bytes());need(receipt['complete'] is True,'cleanup receipt incomplete');report.update(classification='exact-archived-output-cleanup-complete',deletion_receipt_sha256=read(run/'deletion-receipt.json')[0]['sha256']);cancellation.check();code=0
  except guard.Cancelled as exc:cancellation.defer();code=128+exc.signum;report['error']=str(exc)
  except BaseException as exc:code=124 if isinstance(exc,deadline.SymbolicTimeout) else (86 if isinstance(exc,guard.ResourceAbort) else 2);report.update(error=repr(exc),resource_abort=isinstance(exc,guard.ResourceAbort),timed_out=isinstance(exc,deadline.SymbolicTimeout))
  finally:
   groups=[]
   for row in report['phases']:
    if row.get('started'):
     try:os.killpg(row['process_group'],0)
     except ProcessLookupError:continue
     except OSError:pass
     groups.append(row['process_group'])
   report['owned_groups_confirmed_gone']=not groups;pending=cancellation.pending if groups else cancellation.seal()
   if groups or pending is not None:code=128+pending if pending is not None else 2;report.update(classification='inconclusive',cleanup_unresolved_groups=groups)
   report.update(exit_code=code,elapsed_seconds=time.monotonic()-started,terminal_cancellation_cutoff_sealed=cancellation.sealed,cancellation_signals=list(cancellation.received));guard.write_json(run/'result.json',report)
 print(json.dumps(dict(result=str(run/'result.json'),exit_code=code)));return code
if __name__=='__main__':sys.exit(main())
