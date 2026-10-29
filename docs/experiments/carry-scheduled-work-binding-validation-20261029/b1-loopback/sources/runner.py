#!/usr/bin/env python3
"""Prospective loopback-only B1 runner; blocked until durable classes and root review."""
import argparse, fcntl, shlex, hashlib, importlib.util, ipaddress, json, math, os, shutil, signal, socket, subprocess, sys, time, uuid
from pathlib import Path
sys.dont_write_bytecode=True
PLAN=Path('/private/tmp/keeper-binding-b1-loopback-plan.json')
CAP=256*1024**2; ACTIVE_CAP=CAP-1024**2; RECEIPT_CAP=256*1024
GUARD_SHA='07915a155e307eb47fa796264f52ee8f35d490f156832fad150eeae293a37b89'
HELPER_SHA='68dd3b6f654615563dc3c9c113ca6354340766ef1caf9192898e88bc6cc7a9de'
def need(ok,msg):
    if not ok: raise ValueError(msg)
def sha(p):
    h=hashlib.sha256()
    with Path(p).open('rb') as f:
        for b in iter(lambda:f.read(65536),b''): h.update(b)
    return h.hexdigest()
def load(p,name):
    spec=importlib.util.spec_from_file_location(name,p);m=importlib.util.module_from_spec(spec);spec.loader.exec_module(m);return m
def footprint(run):
    logical=allocated=count=0
    for f in [run,*run.rglob('*')]:
        try:
            need(not f.is_symlink(),'run-directory symlink refused');st=f.stat()
        except FileNotFoundError: continue
        allocated+=st.st_blocks*512
        if f.is_file(): logical+=st.st_size;count+=1
    need(count<=4096,'run file count cap');return max(logical,allocated)
def write_receipt(path,value):
    raw=(json.dumps(value,indent=2)+'\n').encode();need(len(raw)<=RECEIPT_CAP,'receipt cap')
    with path.open('xb') as f:f.write(raw)
def publish_result(run,report):
    pending=run/'result.pending.json';write_receipt(pending,report)
    observed=footprint(run);report['final_run_footprint_bytes']=observed
    if observed>CAP:report.update(exit_code=86,classification='inconclusive',resource_abort=True,output_cap_exceeded=True)
    raw=(json.dumps(report,indent=2)+'\n').encode();need(len(raw)<=RECEIPT_CAP,'final receipt cap')
    pending.write_bytes(raw);os.replace(pending,run/'result.json');return report['exit_code']
def listener_rows(raw,port):
    rows=[];pid=None
    for line in raw.splitlines():
        if line.startswith('p') and line[1:].isdigit():pid=int(line[1:])
        elif line.startswith('f'):continue  # Optional file-descriptor marker.
        elif line.startswith('n'):
            name=line[1:];need(pid is not None and name.endswith(':'+str(port)),'listener field/port mismatch')
            need(name in ('127.0.0.1:'+str(port),'[::1]:'+str(port)),'ambiguous/nonloopback listener name')
            address=name[:-(len(str(port))+1)]
            if address.startswith('[') and address.endswith(']'):address=address[1:-1]
            need(address in ('127.0.0.1','::1') and ipaddress.ip_address(address).is_loopback,'listener is not explicit allowed loopback')
            rows.append({'pid':pid,'name':name,'address':address})
        else:raise ValueError('unrecognized lsof field')
    return rows
def owner_ok(rows,pid,port):
    return bool(rows) and type(pid) is int and type(port) is int and 1<=port<=65535 and all(
        type(r) is dict and type(r.get('pid')) is int and r['pid']==pid and
        ((r.get('address')=='127.0.0.1' and r.get('name')=='127.0.0.1:'+str(port)) or
         (r.get('address')=='::1' and r.get('name')=='[::1]:'+str(port))) for r in rows)
def stop_owned(registry,name,handle):
    need(name in registry and registry[name][0] is handle and registry[name][1]==handle.pid,'refuse unregistered cleanup handle')
    if handle.poll() is None:
        handle.terminate()
        try:handle.wait(timeout=3)
        except subprocess.TimeoutExpired:handle.kill();handle.wait(timeout=2)
    return handle.returncode
def check_clock(deadline,pending,clock=time.monotonic):
    need(type(deadline) in (int,float) and math.isfinite(deadline),'invalid shared deadline')
    if pending:raise InterruptedError('cancelled signal '+str(pending[0]))
    if clock()>=deadline:raise TimeoutError('B1 shared600s deadline')
def verify(p,a):
    for name,item in p['pins'].items():
        f=Path(item['path']);need(f.is_file() and str(f.resolve())==item['resolved'] and f.stat().st_size==item['bytes'] and sha(f)==item['sha256'],'changed pin: '+name)
    need(a.package_identity(p['package']['root'])==p['package'],'package tree changed')
    return {k:v['sha256'] for k,v in p['pins'].items()}
def authenticated_plan(expected_sha,supplied=None):
    raw=PLAN.read_bytes()
    need(type(expected_sha) is str and hashlib.sha256(raw).hexdigest()==expected_sha,'frozen plan SHA differs')
    trusted=json.loads(raw)
    need(type(trusted) is dict,'frozen plan must be an object')
    if supplied is not None:
        need(type(supplied) is dict and json.dumps(supplied,sort_keys=True,separators=(',',':'),allow_nan=False)==json.dumps(trusted,sort_keys=True,separators=(',',':'),allow_nan=False),'supplied plan differs from authenticated bytes')
    return trusted
def transport_ready(p):
    need(p.get('launch_state')=='ROOT-REVIEWED-READY','prospective B1 requires root review and durable class repin')
    directory=p.get('durable_helper_classes_dir')
    need(type(directory) is str and Path(directory).is_absolute(),'durable helper class directory not fixed')
    root=Path(directory);need(root.is_dir() and not root.is_symlink(),'durable helper directory missing/symlink')
    names={'KeeperBindingLoopbackServer.class','KeeperBindingLoopbackServer$1.class'}
    need({f.name for f in root.iterdir()}==names,'helper directory must contain exactly two classes')
    for key in ('helper_outer','helper_inner'):
        item=p['pins'][key];f=Path(item['path'])
        need(f.parent==root and not f.is_symlink() and f.is_file() and sha(f)==item['sha256'] and f.stat().st_size==item['bytes'],'helper class directory/hash mismatch')
    item=p['pins']['classcheck'];need(sha(item['path'])==item['sha256'],'class checker changed')
    checker=load(item['path'],'b1_loopback_api')
    return checker.verify(checker.parse(Path(p['pins']['helper_outer']['path']).read_bytes()),checker.parse(Path(p['pins']['helper_inner']['path']).read_bytes()))
def java_command(p,run,port):
    return [p['pins']['java']['path'],'-Xmx1024m','-XX:+UseG1GC','-Djava.io.tmpdir='+str(run/'java-tmp'),
            '-Duser.home='+str(run/'java-home'),'-cp',p['durable_helper_classes_dir']+os.pathsep+p['pins']['apalache_jar']['path'],
            'KeeperBindingLoopbackServer',str(port)]
def foreign_helper_java(command,p):
    try:words=shlex.split(command)
    except ValueError:return False
    for flag in ('-cp','-classpath','--class-path'):
        if flag in words:
            i=words.index(flag)
            return i+2<len(words) and words[i+2]=='KeeperBindingLoopbackServer' and p['pins']['apalache_jar']['path'] in words[i+1].split(os.pathsep)
    return False
def supervise(p,run,deadline,plan_sha=None):
    p=authenticated_plan(plan_sha,p)
    transport_ready(p)
    need(os.getpgrp()==os.getpid() and os.getppid()==int(os.environ['B1_OUTER_PID']),'supervisor must be guarded group leader')
    c=load(p['pins']['core']['path'],'b1_core_child');registry={};pending=[];report={'classification':'inconclusive','client_exit':None,'cleanup':{}}
    def received(sig,frame):pending.append(sig)
    for sig in (signal.SIGTERM,signal.SIGHUP,signal.SIGINT):signal.signal(sig,received)
    def check():
        check_clock(deadline,pending)
    def probe(port):
        check();cmd=[p['pins']['lsof']['path'],'-nP','-iTCP:'+str(port),'-sTCP:LISTEN','-Fpn']
        r=subprocess.run(cmd,capture_output=True,text=True,timeout=min(3,max(.1,deadline-time.monotonic())))
        need(r.returncode in (0,1) and not r.stderr.strip(),'listener monitor unavailable')
        rows=listener_rows(r.stdout,port);need(r.returncode==0 or not rows,'lsof exit/rows mismatch')
        with (run/'listener.jsonl').open('a') as out:out.write(json.dumps({'command':cmd,'exit':r.returncode,'rows':rows})+'\n')
        return rows
    code=2
    try:
        check();need(footprint(run)<=ACTIVE_CAP,'active output cap')
        with socket.socket() as reservation:
            reservation.bind(('127.0.0.1',0));port=reservation.getsockname()[1]
            need(not probe(port),'preexisting server/port refused')
        for name in ['java-tmp','java-home','tmp']: (run/name).mkdir()
        java=java_command(p,run,port)
        env={'PATH':'/usr/bin:/bin','TMPDIR':str(run/'tmp')}
        with (run/'server.stdout').open('xb') as out,(run/'server.stderr').open('xb') as err:
            server=subprocess.Popen(java,cwd=run,env=env,stdout=out,stderr=err);registry['server']=(server,server.pid)
        need(os.getpgid(server.pid)==os.getpgrp(),'server escaped owned group')
        report.update(server_command=java,server_pid=server.pid,owned_pgid=os.getpgrp(),port=port)
        while True:
            check();need(server.poll() is None,'owned Java exited before readiness')
            rows=probe(port)
            if rows:
                need(owner_ok(rows,server.pid,port),'listener is foreign/nonloopback');break
            time.sleep(.2)
        need(os.getpgid(server.pid)==os.getpgrp(),'listener PGID differs')
        model=str(run/'keeper_scheduled_work_binding.qnt')
        cli=[p['pins']['node']['path'],'--max-old-space-size=256','--require',p['pins']['hook']['path'],p['pins']['cli']['path'],
             'verify',model,'--backend=apalache','--apalache-version=0.56.1','--server-endpoint=127.0.0.1:'+str(port),
             '--max-steps=14','--invariant='+c.GOAL,'--out='+str(run/'client.json'),'--out-itf='+str(run/'cex.itf.json')]
        env={'PATH':'/usr/bin:/bin','TMPDIR':str(run/'tmp'),'NO_COLOR':'1',
             'B1_PLAN':str(PLAN),'B1_RUN':str(run),'B1_MODEL':model,'B1_PORT':str(port)}
        with (run/'client.stdout').open('xb') as out,(run/'client.stderr').open('xb') as err:
            client=subprocess.Popen(cli,cwd=run,env=env,stdout=out,stderr=err);registry['client']=(client,client.pid)
        need(os.getpgid(client.pid)==os.getpgrp(),'client escaped owned group');report.update(client_command=cli,client_pid=client.pid)
        while client.poll() is None:
            check();need(server.poll() is None,'owned Java exited during CHECK');time.sleep(.1)
        check();report['client_exit']=client.returncode
        need(server.poll() is None and owner_ok(probe(port),server.pid,port),'lost owned loopback listener')
        rpc=[c.strict(line) for line in (run/'rpc.jsonl').read_text().splitlines()]
        report['witness']=c.receipt_check(c.strict((run/'client.json').read_text()),client.returncode,rpc,
            c.strict((run/'cex.itf.json').read_text()),c.strict(Path(p['pins']['typecheck_baseline']['path']).read_text()),sha(run/'keeper_scheduled_work_binding.qnt'))
        runtime=[c.strict(line) for line in (run/'runtime.jsonl').read_text().splitlines()]
        need(len(runtime)==1 and runtime[0].get('versions',{}).get('node')=='23.5.0' and runtime[0].get('quint')=='0.32.0' and runtime[0].get('sourceSha')==c.MODEL_SHA,'runtime metadata differs')
        report['runtime']=runtime;report['classification']='B1-source-projection-reachability-witness-parent-review-required';code=0
    except BaseException as exc:
        report['error']=type(exc).__name__+': '+str(exc)[:1200];code=124 if isinstance(exc,TimeoutError) else 2
    finally:
        for name in ('client','server'):
            if name in registry:
                handle=registry[name][0]
                try:report['cleanup'][name]={'pid':handle.pid,'exit':stop_owned(registry,name,handle)}
                except BaseException as exc:report['cleanup'][name]={'error':str(exc)[:500]};code=2
        if pending:code=128+pending[0];report['cancellation_signals']=pending
        if code:report['classification']='inconclusive'
        report['exit_code']=code;write_receipt(run/'supervisor.json',report)
    return code
def outer(p,plan_sha):
    p=authenticated_plan(plan_sha,p)
    transport_ready(p)
    for name,want in [('guard',GUARD_SHA),('helper',HELPER_SHA)]:need(sha(p['pins'][name]['path'])==want,'guard/helper differs')
    need(sha(p['pins']['stage_a_runner']['path'])==p['pins']['stage_a_runner']['sha256'],'base adapter changed')
    a=load(p['pins']['stage_a_runner']['path'],'b1_base');g=load(p['pins']['guard']['path'],'b1_guard');h=load(p['pins']['helper']['path'],'b1_deadline')
    run=Path('/private/tmp')/('keeper-binding-b1-'+uuid.uuid4().hex);run.mkdir(mode=0o700)
    started=time.monotonic();report={'phases':[],'classification':'inconclusive','resource_abort':False,'timed_out':False,
        'plan_sha256':plan_sha,'deadline_seconds':600,'output_cap_bytes':CAP,'active_output_cap_bytes':ACTIVE_CAP,'approved_additional_reserve_bytes':CAP}
    old=g.snapshot
    def sample(*args,**kw):
        rows=old(*args,**kw);size=footprint(run);report['peak_run_footprint_bytes']=max(size,report.get('peak_run_footprint_bytes',0))
        if size>ACTIVE_CAP:raise g.ResourceAbort('B1 active run/output cap255MiB exceeded;1MiB receipt reserve')
        # Same source-specific additional-consumer policy as reviewed StageA V3/V4.
        candidates=[r for r in rows if Path(r['executable']).name in ('node','java','quint_evaluator') and (kw.get('prelaunch',False) or r['pgid']!=kw.get('pgid'))]
        commands={}
        if any(Path(r['executable']).name in ('node','java') for r in candidates):
            try:commands=a.command_rows(g.probe([str(g.PS),'-ww','-axo','pid=,pgid=,args=']))
            except ValueError as exc:raise g.ResourceAbort(str(exc)) from exc
            if os.getpid() not in commands:raise g.ResourceAbort('command monitor omitted runner')
        markers=[('quint-cli',p['pins']['cli']['path'],False),('quint-package',p['package']['root'],True),('B1-model',str(run/'keeper_scheduled_work_binding.qnt'),False),('B1-hook',p['pins']['hook']['path'],False)]
        for row in candidates:
            match=commands.get(row['pid'])
            if Path(row['executable']).name!='quint_evaluator' and (match is None or match['pgid']!=row['pgid']):continue
            reason=a.additional_consumer(row,match['command'] if match else '',markers,p['pins']['apalache_jar']['path'],kw.get('prelaunch',False),kw.get('pgid'))
            if not reason and Path(row['executable']).name=='java' and foreign_helper_java(match['command'],p):reason='foreign-loopback-helper'
            if reason:raise g.ResourceAbort('competing model consumer pid='+str(row['pid'])+' executable='+Path(row['executable']).name+' reason='+reason)
        return rows
    g.snapshot=h.SampledDeadline(sample,started);cancel=g.CancellationGuard(report);code=2
    with g.GLOBAL_LOCK.open('a') as lock,cancel:
        try:
            cancel.install();h.install_interrupt(cancel);fcntl.flock(lock.fileno(),fcntl.LOCK_EX|fcntl.LOCK_NB)
            g.snapshot(report,prelaunch=True);report['before_sha256']=verify(p,a)
            need(str(Path(sys.executable).resolve())==p['pins']['python']['resolved'],'wrong Python')
            need(int(g.probe([str(g.SYSCTL),'-n','hw.memsize']).strip())==8589934592,'guard reviewed for8GiB host')
            need(shutil.disk_usage(g.DATA).free>=g.DISK_FLOOR+CAP,'B1-specific256MiB additional reserve unavailable')
            with Path(p['pins']['model']['path']).open('rb') as src,(run/'keeper_scheduled_work_binding.qnt').open('xb') as dst:shutil.copyfileobj(src,dst)
            need(sha(run/'keeper_scheduled_work_binding.qnt')==p['pins']['model']['sha256'],'copy changed')
            write_receipt(run/'launch.json',{'plan':p,'runner_sha256':sha(__file__),'environment_policy':'explicit minimal mappings;no inherited Java/Node/tool overrides'})
            command=[p['pins']['python']['path'],'-B',str(Path(__file__)),'--supervise','--plan-sha256',plan_sha,'--run',str(run),'--deadline',str(started+600)]
            env={'PATH':'/usr/bin:/bin','B1_OUTER_PID':str(os.getpid())}
            result=g.execute(command,run,env,run,'owned-supervisor',report,cancel)
            if (run/'supervisor.json').is_file():
                sub=json.loads((run/'supervisor.json').read_text());report['supervisor_exit']=sub.get('exit_code');report['supervisor_error']=sub.get('error')
            if type(result) is int and result==124:raise h.SymbolicTimeout('owned supervisor reached shared600s deadline')
            need(type(result) is int and result==0,'B1 supervisor not positive')
            sub=json.loads((run/'supervisor.json').read_text());need(sub.get('exit_code')==0 and sub.get('classification')=='B1-source-projection-reachability-witness-parent-review-required','missing typed supervisor outcome')
            report['witness']=sub['witness'];report['classification']=sub['classification'];code=0
            g.snapshot(report,prelaunch=True);cancel.check()
        except g.Cancelled as exc:cancel.defer();code=128+exc.signum;report['error']=str(exc)
        except BaseException as exc:
            code=124 if isinstance(exc,h.SymbolicTimeout) else (86 if isinstance(exc,g.ResourceAbort) else 2)
            report.update(error=type(exc).__name__+': '+str(exc)[:1200],timed_out=isinstance(exc,h.SymbolicTimeout),resource_abort=isinstance(exc,g.ResourceAbort))
        finally:
            try:
                report['after_sha256']=verify(p,a);need(sha(PLAN)==plan_sha,'plan changed')
                if (run/'keeper_scheduled_work_binding.qnt').exists():need(sha(run/'keeper_scheduled_work_binding.qnt')==p['pins']['model']['sha256'],'copied source changed')
            except BaseException as exc:code=2;report['identity_error']=str(exc)[:1000]
            groups=[]
            for phase in report['phases']:
                if phase.get('started'):
                    try:os.killpg(phase['process_group'],0)
                    except ProcessLookupError:continue
                    except OSError:pass
                    groups.append(phase['process_group'])
            report['owned_groups_confirmed_gone']=not groups;pending=cancel.pending if groups else cancel.seal()
            if groups or pending is not None:code=128+pending if pending is not None else 2;report['cleanup_unresolved_groups']=groups
            if code:report['classification']='inconclusive'
            report.update(exit_code=code,terminal_cancellation_cutoff_sealed=cancel.sealed,cancellation_signals=cancel.received,elapsed_seconds=time.monotonic()-started)
            try:
                report['evidence_sha256']={f.name:sha(f) for f in run.iterdir() if f.is_file()};report['pre_receipt_footprint_bytes']=footprint(run)
            except BaseException as exc:code=2;report.update(classification='inconclusive',retention_error=str(exc)[:500],exit_code=2)
            code=publish_result(run,report)
    print(json.dumps({'result':str(run/'result.json'),'exit_code':code}));return code
def main():
    ap=argparse.ArgumentParser();ap.add_argument('--execute',action='store_true');ap.add_argument('--supervise',action='store_true')
    ap.add_argument('--plan-sha256');ap.add_argument('--run',type=Path);ap.add_argument('--deadline',type=float);args=ap.parse_args()
    if args.execute or args.supervise:p=authenticated_plan(args.plan_sha256)
    if args.supervise:
        need(args.run is not None and args.deadline is not None,'supervisor launch identity')
        return supervise(p,args.run,args.deadline,args.plan_sha256)
    if not args.execute:print(json.dumps({'status':'PROSPECTIVE-NOT-RUN-LOOPBACK-B1','plan':str(PLAN),'sha256':sha(PLAN)}));return 0
    return outer(p,args.plan_sha256)
if __name__=='__main__':sys.exit(main())
