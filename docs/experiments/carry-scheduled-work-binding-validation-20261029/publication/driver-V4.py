#!/usr/bin/env python3
"""Prepare or explicitly run one guarded publication PGID. No repository writes or native compiler/prover jobs."""
import argparse,ast,fcntl,hashlib,importlib.util,json,os,pathlib,re,subprocess,sys,time,uuid
PYTHON=pathlib.Path('/opt/homebrew/Cellar/python@3.14/3.14.7/Frameworks/Python.framework/Versions/3.14/bin/python3.14')
ASSEMBLER=pathlib.Path('/private/tmp/assemble_binding_review_packet.py')
PLAN=pathlib.Path('/private/tmp/carry-scheduled-binding-review-publication-FROZEN-PLAN-V4.json')
GUARD=pathlib.Path('/private/tmp/carry-l6-replay-restore-20261028-d12e7e05b16645c9a9e88c4e1778215e/pins/guard.py')
DEADLINE=GUARD.with_name('helper.py')
PHYSICAL=pathlib.Path('/private/tmp/carry-owned-archived-ir-cleanup.py')
VERIFIER=pathlib.Path('/private/tmp/verify_binding_review_packet.py')
CONTROLS=pathlib.Path('/private/tmp/test_verify_binding_review_packet.py')
PINS={PYTHON:'f245e89c269b4f4b92efced9c0ef59677a12467c62b9aa370151fdb12938adb6',ASSEMBLER:'77842cd657128a74bc59a8e712e65fa0134907f9b9e99d9346741bf219c5d35d',PLAN:'afd9a382675ce29ede70317fce09800691466d340a8214722b8d32fffab27fc6',GUARD:'07915a155e307eb47fa796264f52ee8f35d490f156832fad150eeae293a37b89',DEADLINE:'68dd3b6f654615563dc3c9c113ca6354340766ef1caf9192898e88bc6cc7a9de',PHYSICAL:'7b9001ef44a17fc489ebfb748ed907a3720030137702c3ccd239435ecf0ad364',VERIFIER:'7e0e635507c9dcb669231266d8a18225534661e62127d28f11de3dc500b31efa',CONTROLS:'ff353ad08a0759b309c925a605c4888d58eaacc1ca593af250c335d0d3cd7da4'}
PINS.update({pathlib.Path('/bin/ps'):'5c4fc5869083424097c3593818d465f92eae080ea976acf026a30e7a960174cd',pathlib.Path('/usr/bin/memory_pressure'):'802128d306c957a2ee2f9b87d33cd131162f82d7c7059fb809b7493c4d98fd0c',pathlib.Path('/usr/sbin/sysctl'):'7c163310feced0fae2cc225e96cb98fb57528b62f5eeccbfde4100275b61baca'})
LOCK=pathlib.Path('/private/tmp/carry-foundry-global.lock');RESERVE=64*1024**2
SELF=pathlib.Path(__file__).resolve()
def need(ok,msg):
    if not ok:raise ValueError(msg)
def sha(p):
    h=hashlib.sha256()
    with pathlib.Path(p).open('rb') as f:
        for b in iter(lambda:f.read(65536),b''):h.update(b)
    return h.hexdigest()
def canonical(value):return json.dumps(value,sort_keys=True,separators=(',',':'),allow_nan=False).encode()
def zero(value):return type(value) is int and value==0
def physical(path):
    s=path.lstat();need(stat_regular(s.st_mode) and s.st_nlink==1 and not any(q.is_symlink() for q in (path,*path.parents)),'unsafe physical file: '+str(path));return s
def stat_regular(mode):
    import stat
    return stat.S_ISREG(mode)
def check_pins():
    for p,pin in PINS.items():physical(p);need(sha(p)==pin,'publication input pin changed: '+str(p))
    need(pathlib.Path(sys.executable).resolve()==PYTHON and sys.flags.isolated==1 and sys.flags.no_site==1 and sys.dont_write_bytecode is True,'use exact pinned Python with -I -S -B')
    return {str(p):pin for p,pin in PINS.items()}|{str(SELF):sha(SELF)}
def load(path,pin,name):
    need(sha(path)==pin,'module pin changed');sys.dont_write_bytecode=True;spec=importlib.util.spec_from_file_location(name,path);m=importlib.util.module_from_spec(spec);spec.loader.exec_module(m);return m

def facts(value):
    need(type(value) is dict and set(value)=={'native70','native80k','model','scope'},'portable verification scope differs')
    for key,expected in [('native70',{'sources':54,'artifacts':9,'executed_bodies':70,'original_wrapper_exit':0}),('native80k',{'sources':53,'artifacts':8,'executed_bodies':8,'original_wrapper_exit':2})]:
        row=value[key];need(all(type(row.get(k)) is int and row[k]==v for k,v in expected.items()) and re.fullmatch('[0-9a-f]{64}',row.get('settings_sha256','')),'native proof facts differ')
    model=value['model'];expected={'directed_tests':18,'samples_each':100,'simulation_samples':10000,'maximum_steps':30,'trace_states':31}
    need(all(type(model.get(k)) is int and model[k]==v for k,v in expected.items()) and canonical(model.get('witness_counts'))==canonical([1195,435,39,0]),'bounded model measurements differ')
    need(model.get('qualification')=='bounded observations only; zero is not reachability evidence; no symbolic/Lean/Halmos/Apalache proof' and value['scope']=='review evidence only; no merge/deploy/adoption/campaign/formal proof','scope qualification differs')
    package=model['reported_package_identity'];need(type(package.get('files')) is int and package['files']==4664 and package.get('sha256')=='f874ae63b40ed6e64054a178589ba1f21124d5733d2b29706c73ae24dbbe8965','reported model package identity differs')
    return value

def single_json(path):
    need(path.stat().st_size<=65536,'assembler stdout cap');lines=path.read_text().splitlines();need(len(lines)==1 and lines[0].strip(),'assembler must emit exactly one JSON line');value=json.loads(lines[0]);need(type(value) is dict,'assembler result not object');return value

def packet_snapshot(root,manifest_sha):
    need(root.parent==pathlib.Path('/private/tmp') and re.fullmatch('carry-scheduled-binding-review-packet-[0-9a-f]{32}',root.name) and root.is_dir() and root.stat().st_uid==os.getuid() and not any(p.is_symlink() for p in (root,*root.parents)),'packet is not a unique owned namespace')
    manifest=root/'MANIFEST.json';physical(manifest);need(manifest.stat().st_size<=8*1024**2 and sha(manifest)==manifest_sha,'manifest pin differs before controls');data=json.loads(manifest.read_bytes())
    expected={'MANIFEST.json','ASSEMBLY_RECEIPT.json','verify_packet.py','test_verify_packet.py','README.md','binding-review-content.tar.gz','dependencies/focused70-and-failed227-outputs.tar.gz'}|{s['packet_path'] for s in data['publication_sources']};actual={str(p.relative_to(root)) for p in root.rglob('*') if p.is_file()};need(actual==expected and len(actual)==16,'packet file inventory differs')
    for p in root.rglob('*'):need(not p.is_symlink(),'packet symlink')
    need(sha(root/'verify_packet.py')==PINS[VERIFIER] and sha(root/'test_verify_packet.py')==PINS[CONTROLS],'portable program pins differ')
    return {rel:sha(root/rel) for rel in sorted(actual)}

def controls_outcomes(path):
    need(path.stat().st_size<=1024*1024,'controls stderr cap');text=path.read_text();tree=ast.parse(CONTROLS.read_text());classes=[n for n in tree.body if isinstance(n,ast.ClassDef) and n.name=='PortableControls'];need(len(classes)==1,'control class differs')
    expected={n.name for n in classes[0].body if isinstance(n,ast.FunctionDef) and n.name.startswith('test_')};need(len(expected)==19,'expected nineteen control methods')
    observed=[]
    for line in text.splitlines():
        match=re.fullmatch(r'(test_\w+) \([^)]*\.PortableControls\.\1\) \.\.\. ok',line)
        if match:observed.append(match[1])
    need(len(observed)==19 and len(set(observed))==19 and set(observed)==expected,'named control results incomplete/nonpositive')
    need(len(re.findall(r'^Ran 19 tests in [0-9.]+s$',text,re.M))==1 and text.strip().splitlines()[-1]=='OK' and not re.search(r'FAIL|ERROR|skipped',text),'control summary nonpositive')
    return observed

def phase(command,run,label,report,save):
    row={'label':label,'command':command,'started':False,'process_group':os.getpgrp()};report['phases'].append(row);save()
    with (run/(label+'.stdout')).open('xb') as out,(run/(label+'.stderr')).open('xb') as err:
        env=dict(os.environ,NO_COLOR='1');env.pop('FORCE_COLOR',None);env.pop('CLICOLOR_FORCE',None)
        child=subprocess.Popen(command,stdout=out,stderr=err,env=env,start_new_session=False);row.update(pid=child.pid,started=True);save();row['exit_code']=child.wait()
    for suffix in ('stdout','stderr'):row[suffix+'_sha256']=sha(run/(label+'.'+suffix))
    save();need(zero(row['exit_code']),label+' failed');return row

def worker(run,token):
    need(run.parent==pathlib.Path('/private/tmp') and re.fullmatch('carry-binding-publication-driver-[0-9a-f]{32}',run.name),'unsafe worker output root');launch=json.loads((run/'launch.json').read_text());need(launch['token']==token and launch['parent_pid']==os.getppid() and launch['driver_sha256']==sha(SELF),'worker requires exact live parent launch')
    check_pins();report={'complete':False,'phases':[],'worker_pid':os.getpid(),'process_group':os.getpgrp(),'standalone_verify':'not repeated; isolated assembler CLI runs exact pinned portable verifier readback'};lock=None;helper=load(PHYSICAL,PINS[PHYSICAL],'publication_worker_checks');fd=os.open(run/'worker.json',os.O_WRONLY|os.O_CREAT|os.O_EXCL|os.O_NOFOLLOW,0o600)
    try:
        helper.persist(fd,report);existing={str(p) for p in pathlib.Path('/private/tmp').glob('carry-scheduled-binding-review-packet-*')}
        command=[str(PYTHON),'-I','-S','-B',str(ASSEMBLER),'--plan',str(PLAN),'--plan-sha256',PINS[PLAN],'--assemble'];phase(command,run,'assemble',report,lambda:helper.persist(fd,report));helper.persist(fd,report)
        result=single_json(run/'assemble.stdout');root=pathlib.Path(result['packet_root']);need(str(root) not in existing,'assembler reused an existing packet');manifest_sha=result['manifest_sha256'];need(type(manifest_sha) is str and re.fullmatch('[0-9a-f]{64}',manifest_sha),'bad assembler manifest SHA')
        report['portable_facts']=facts(result['verification']);need(result.get('repository_writes')==0 and result.get('native_jobs')==0,'assembler scope differs');before=packet_snapshot(root,manifest_sha);report.update(packet_root=str(root),manifest_sha256=manifest_sha)
        # The assembler CLI has exited/released its mutex and RSS. A competing winner means stop, never retry.
        lock=os.open(LOCK,os.O_RDWR|os.O_CREAT|os.O_NOFOLLOW,0o600);s=os.fstat(lock);need(stat_regular(s.st_mode) and s.st_nlink==1,'unsafe controls mutex');fcntl.flock(lock,fcntl.LOCK_EX|fcntl.LOCK_NB);helper.idle();report['controls_mutex_acquired']=True;helper.persist(fd,report)
        command=[str(PYTHON),'-I','-S','-B',str(root/'test_verify_packet.py'),'--packet-root',str(root),'--manifest-sha256',manifest_sha,'-v'];phase(command,run,'controls',report,lambda:helper.persist(fd,report))
        report['positive_control_methods']=controls_outcomes(run/'controls.stderr');need(packet_snapshot(root,manifest_sha)==before,'packet changed during isolated controls');report['packet_files_conserved']=True;check_pins();report.update(complete=True,repository_writes=0,native_compiler_prover_jobs=0);helper.persist(fd,report);print(json.dumps({'worker_report':str(run/'worker.json'),'complete':True,'packet_root':str(root),'manifest_sha256':manifest_sha}));return 0
    except BaseException as exc:report.update(error=type(exc).__name__+': '+str(exc));helper.persist(fd,report);print(json.dumps({'worker_report':str(run/'worker.json'),'complete':False,'error':report['error']}));return 2
    finally:
        if lock is not None:os.close(lock)
        os.close(fd)

def main():
    ap=argparse.ArgumentParser(description=__doc__);ap.add_argument('--execute',action='store_true');ap.add_argument('--worker',type=pathlib.Path);ap.add_argument('--token');args=ap.parse_args()
    if args.worker is not None:sys.exit(worker(args.worker,args.token))
    if not args.execute:print(json.dumps({'mode':'prepared','assembler_sha256':PINS[ASSEMBLER],'frozen_plan_sha256':PINS[PLAN],'owned_process_groups':1,'deadline_seconds':600,'additional_output_reserve_bytes':RESERVE,'repository_writes':0,'native_compiler_prover_jobs':0}));return
    pins=check_pins();assembler=load(ASSEMBLER,PINS[ASSEMBLER],'publication_assembler_inputs');p=assembler.plan(PLAN,PINS[PLAN]);guard=load(GUARD,PINS[GUARD],'publication_guard');deadline=load(DEADLINE,PINS[DEADLINE],'publication_deadline');run=pathlib.Path('/private/tmp')/('carry-binding-publication-driver-'+uuid.uuid4().hex);run.mkdir();token=uuid.uuid4().hex;started=time.monotonic();code=2;before=None
    report={'phases':[],'classification':'inconclusive','resource_abort':False,'timed_out':False,'deadline_seconds':600,'additional_output_reserve_bytes':RESERVE,'pins_before_sha256':pins,'runner_sha256':sha(SELF),'scope':'private packet assembly and isolated portable controls; no repository writes/native compiler/prover jobs','mutex_policy':'assembler CLI owns phase1; supervisor acquires nonblocking mutex before controls; stop if gap is won by another job'}
    guard.snapshot=deadline.SampledDeadline(guard.snapshot,started);cancellation=guard.CancellationGuard(report)
    with cancellation:
        try:
            cancellation.install();deadline.install_interrupt(cancellation);guard.snapshot(report,prelaunch=True);need(__import__('shutil').disk_usage(guard.DATA).free-RESERVE>=guard.DISK_FLOOR,'publication reserve insufficient');before=assembler.inspect(p);report['package_input_files']=len(before)
            launch={'token':token,'parent_pid':os.getpid(),'driver_sha256':sha(SELF)};guard.write_json(run/'launch.json',launch);command=[str(PYTHON),'-I','-S','-B',str(SELF),'--worker',str(run),'--token',token];report['command']=command
            status=guard.execute(command,run,dict(os.environ),run,'publication-worker',report,cancellation);report['worker_exit_code']=status;need(zero(status),'guarded publication worker failed')
            result=json.loads((run/'worker.json').read_bytes());need(result.get('complete') is True and result.get('packet_files_conserved') is True and len(result.get('positive_control_methods',[]))==19 and [x['label'] for x in result['phases']]==['assemble','controls'] and all(zero(x['exit_code']) for x in result['phases']),'worker evidence incomplete')
            report['portable_facts']=facts(result['portable_facts']);report.update(packet_root=result['packet_root'],manifest_sha256=result['manifest_sha256'],positive_control_methods=result['positive_control_methods'],worker_report_sha256=sha(run/'worker.json'));guard.snapshot(report,prelaunch=True);cancellation.check();code=0;report['classification']='packet-assembly-and-isolated-controls-complete-parent-review-required'
        except guard.Cancelled as exc:cancellation.defer();code=128+exc.signum;report.update(error=str(exc),classification='inconclusive')
        except BaseException as exc:
            code=124 if isinstance(exc,deadline.SymbolicTimeout) else (86 if isinstance(exc,guard.ResourceAbort) else 2);report.update(error=type(exc).__name__+': '+str(exc),resource_abort=isinstance(exc,guard.ResourceAbort),timed_out=isinstance(exc,deadline.SymbolicTimeout),classification='inconclusive')
        finally:
            try:
                need(check_pins()==pins and (before is None or assembler.inspect(p)==before),'package inputs changed');report['package_inputs_conserved']=True;report['pins_after_sha256']=check_pins()
            except BaseException as exc:report.update(identity_error=str(exc),classification='inconclusive');code=2
            groups=[]
            for row in report['phases']:
                if row.get('started'):
                    try:os.killpg(row['process_group'],0)
                    except ProcessLookupError:continue
                    except OSError:pass
                    groups.append(row['process_group'])
            report['owned_groups_confirmed_gone']=not groups;pending=cancellation.pending if groups else cancellation.seal()
            if groups or pending is not None:code=128+pending if pending is not None else 2;report.update(classification='inconclusive',cleanup_unresolved_groups=groups)
            report.update(exit_code=code,elapsed_seconds=time.monotonic()-started,terminal_cancellation_cutoff_sealed=cancellation.sealed,cancellation_signal_count=cancellation.received_count,cancellation_signals=list(cancellation.received));guard.write_json(run/'result.json',report)
    print(json.dumps({'result':str(run/'result.json'),'exit_code':code}));sys.exit(code)
if __name__=='__main__':main()
