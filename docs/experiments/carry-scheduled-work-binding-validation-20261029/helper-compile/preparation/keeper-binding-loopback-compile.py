#!/usr/bin/env python3
"""Compile the one local loopback helper under the unchanged inherited resource guard. Never starts a server."""
import argparse,fcntl,hashlib,importlib.util,json,os,shutil,sys,time,uuid
from pathlib import Path
sys.dont_write_bytecode=True
PLAN=Path('/private/tmp/keeper-binding-loopback-compile-plan.json')
CAP=64*1024**2;ACTIVE=CAP-1024**2;RECEIPT=256*1024
GUARD_SHA='07915a155e307eb47fa796264f52ee8f35d490f156832fad150eeae293a37b89'
HELPER_SHA='68dd3b6f654615563dc3c9c113ca6354340766ef1caf9192898e88bc6cc7a9de'
def need(ok,msg):
    if not ok:raise ValueError(msg)
def sha(p):
    h=hashlib.sha256()
    with Path(p).open('rb') as f:
        for block in iter(lambda:f.read(65536),b''):h.update(block)
    return h.hexdigest()
def load(path,name):
    s=importlib.util.spec_from_file_location(name,path);m=importlib.util.module_from_spec(s);s.loader.exec_module(m);return m
def footprint(root):
    logical=allocated=count=0
    for p in [root,*root.rglob('*')]:
        try:need(not p.is_symlink(),'artifact symlink refused');s=p.stat()
        except FileNotFoundError:continue
        allocated+=s.st_blocks*512
        if p.is_file():logical+=s.st_size;count+=1
    need(count<=256,'helper artifact count cap');return max(logical,allocated)
def write(path,data):
    raw=(json.dumps(data,indent=2)+'\n').encode();need(len(raw)<=RECEIPT,'receipt cap')
    with path.open('xb') as f:f.write(raw)
def publish(run,report):
    tmp=run/'result.pending.json';write(tmp,report);report['final_footprint_bytes']=footprint(run)
    if report['final_footprint_bytes']>CAP:report.update(exit_code=86,classification='inconclusive',resource_abort=True,artifact_cap_exceeded=True)
    raw=(json.dumps(report,indent=2)+'\n').encode();need(len(raw)<=RECEIPT,'final receipt cap');tmp.write_bytes(raw);os.replace(tmp,run/'result.json');return report['exit_code']
def command(p,run):
    return [p['pins']['javac']['path'],'-J-Xmx256m','-J-Djava.io.tmpdir='+str(run/'tmp'),'-J-Duser.home='+str(run/'home'),
            '--release','17','-proc:none','-implicit:none','-encoding','UTF-8','-classpath',p['pins']['apalache_jar']['path'],
            '-d',str(run/'classes'),str(run/'KeeperBindingLoopbackServer.java')]
def verify_pins(p):
    for name,item in p['pins'].items():
        f=Path(item['path']);need(f.is_file() and str(f.resolve())==item['resolved'] and f.stat().st_size==item['bytes'] and sha(f)==item['sha256'],'changed pin: '+name)
    hold=json.loads(Path(p['pins']['b1_hold']['path']).read_text());need(hold.get('status')=='BLOCKED-UNEXECUTED-WILDCARD' and hold.get('safe_b1_plan_ready') is False,'B1 hold changed')
    return {k:v['sha256'] for k,v in p['pins'].items()}
def outputs(run,checker):
    folder=run/'classes';paths=[p for p in folder.rglob('*') if p.is_file() or p.is_symlink()]
    names=sorted(str(p.relative_to(folder)) for p in paths)
    need(names==['KeeperBindingLoopbackServer$1.class','KeeperBindingLoopbackServer.class'],'unexpected/missing compiled output')
    need(all(not p.is_symlink() and p.stat().st_size<=2*1024**2 for p in paths),'compiled output type/size')
    gate=checker.verify(checker.parse((folder/'KeeperBindingLoopbackServer.class').read_bytes()),checker.parse((folder/'KeeperBindingLoopbackServer$1.class').read_bytes()))
    return {'api':gate,'class_sha256':{p.name:sha(p) for p in paths},'class_bytes':{p.name:p.stat().st_size for p in paths}}
def execute(p,plan_sha):
    need(plan_sha==sha(PLAN),'explicit frozen-plan SHA required')
    need(sha(p['pins']['guard']['path'])==GUARD_SHA and sha(p['pins']['deadline']['path'])==HELPER_SHA,'guard/deadline pin changed')
    for key in ('base_adapter','classcheck'):need(sha(p['pins'][key]['path'])==p['pins'][key]['sha256'],'adapter pin changed')
    g=load(p['pins']['guard']['path'],'loopback_compile_guard');h=load(p['pins']['deadline']['path'],'loopback_compile_deadline')
    a=load(p['pins']['base_adapter']['path'],'loopback_compile_base');checker=load(p['pins']['classcheck']['path'],'loopback_compiled_api')
    run=Path('/private/tmp')/('keeper-binding-loopback-compile-'+uuid.uuid4().hex);run.mkdir(mode=0o700);started=time.monotonic()
    report={'phases':[],'classification':'inconclusive','resource_abort':False,'timed_out':False,'plan_sha256':plan_sha,
            'deadline_seconds':600,'approved_additional_reserve_bytes':CAP,'artifact_cap_bytes':CAP,'active_cap_bytes':ACTIVE}
    original=g.snapshot
    def sample(*args,**kw):
        rows=original(*args,**kw);used=footprint(run);report['peak_footprint_bytes']=max(used,report.get('peak_footprint_bytes',0))
        if used>ACTIVE:raise g.ResourceAbort('helper active artifact cap63MiB exceeded')
        candidates=[r for r in rows if Path(r['executable']).name in ('javac','node','java','quint_evaluator') and (kw.get('prelaunch',False) or r['pgid']!=kw.get('pgid'))]
        commands={}
        if any(Path(r['executable']).name in ('node','java') for r in candidates):
            try:commands=a.command_rows(g.probe([str(g.PS),'-ww','-axo','pid=,pgid=,args=']))
            except ValueError as exc:raise g.ResourceAbort(str(exc)) from exc
            if os.getpid() not in commands:raise g.ResourceAbort('command monitor omitted helper runner')
        markers=[('quint-cli',p['pins']['quint_cli']['path'],False),('quint-package',p['quint_package_root'],True)]
        for row in candidates:
            if Path(row['executable']).name=='javac':raise g.ResourceAbort('competing javac pid='+str(row['pid']))
            info=commands.get(row['pid'])
            if Path(row['executable']).name!='quint_evaluator' and (info is None or info['pgid']!=row['pgid']):continue
            reason=a.additional_consumer(row,info['command'] if info else '',markers,p['pins']['apalache_jar']['path'],kw.get('prelaunch',False),kw.get('pgid'))
            if reason:raise g.ResourceAbort('competing verification consumer pid='+str(row['pid'])+' executable='+Path(row['executable']).name+' reason='+reason)
        return rows
    g.snapshot=h.SampledDeadline(sample,started);cancel=g.CancellationGuard(report);code=2
    with g.GLOBAL_LOCK.open('a') as lock,cancel:
        try:
            cancel.install();h.install_interrupt(cancel);fcntl.flock(lock.fileno(),fcntl.LOCK_EX|fcntl.LOCK_NB)
            g.snapshot(report,prelaunch=True);report['before_sha256']=verify_pins(p)
            need(str(Path(sys.executable).resolve())==p['pins']['python']['resolved'],'wrong Python interpreter')
            need(int(g.probe([str(g.SYSCTL),'-n','hw.memsize']).strip())==8589934592,'guard reviewed for8GiB host')
            need(shutil.disk_usage(g.DATA).free>=g.DISK_FLOOR+CAP,'helper-specific64MiB additional reserve unavailable')
            for folder in ('classes','tmp','home'):(run/folder).mkdir()
            with Path(p['pins']['source']['path']).open('rb') as src,(run/'KeeperBindingLoopbackServer.java').open('xb') as dst:shutil.copyfileobj(src,dst)
            need(sha(run/'KeeperBindingLoopbackServer.java')==p['pins']['source']['sha256'],'copied source mismatch')
            cmd=command(p,run);env={'TMPDIR':str(run/'tmp'),'PATH':'/usr/bin:/bin'}
            write(run/'launch.json',{'command':cmd,'environment':env,'pins':p,'runner_sha256':sha(__file__)})
            result=g.execute(cmd,run,env,run,'helper-javac',report,cancel)
            need(type(result) is int and result==0,'javac nonzero/noninteger outcome')
            report['compiled']=outputs(run,checker);report['classification']='loopback-helper-compiled-api-checked-not-runtime-tested-parent-review-required';code=0
            g.snapshot(report,prelaunch=True);cancel.check()
        except g.Cancelled as exc:cancel.defer();code=128+exc.signum;report['error']=str(exc)
        except BaseException as exc:
            code=124 if isinstance(exc,h.SymbolicTimeout) else (86 if isinstance(exc,g.ResourceAbort) else 2)
            report.update(error=type(exc).__name__+': '+str(exc)[:1200],resource_abort=isinstance(exc,g.ResourceAbort),timed_out=isinstance(exc,h.SymbolicTimeout))
        finally:
            try:
                report['after_sha256']=verify_pins(p);need(sha(PLAN)==plan_sha,'frozen plan changed')
                if (run/'KeeperBindingLoopbackServer.java').exists():need(sha(run/'KeeperBindingLoopbackServer.java')==p['pins']['source']['sha256'],'copied source changed')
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
            try:report['evidence_sha256']={str(f.relative_to(run)):sha(f) for f in run.rglob('*') if f.is_file()}
            except BaseException as exc:code=2;report.update(exit_code=2,classification='inconclusive',retention_error=str(exc)[:500])
            code=publish(run,report)
    print(json.dumps({'result':str(run/'result.json'),'exit_code':code}));return code
def main():
    ap=argparse.ArgumentParser();ap.add_argument('--execute',action='store_true');ap.add_argument('--plan-sha256');args=ap.parse_args()
    if not args.execute:print(json.dumps({'status':'PREPARED-NOT-RUN-COMPILE-ONLY','plan':str(PLAN),'sha256':sha(PLAN)}));return 0
    return execute(json.loads(PLAN.read_text()),args.plan_sha256)
if __name__=='__main__':sys.exit(main())
