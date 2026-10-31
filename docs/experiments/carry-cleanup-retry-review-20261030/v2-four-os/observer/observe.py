#!/usr/bin/env python3
"""Review-only observation of four existing controls. Parent supervision required."""
import hashlib, importlib.util, json, os, selectors, subprocess, sys, time, unittest
from pathlib import Path
sys.dont_write_bytecode = True
HERE = Path(__file__).resolve().parent
SOURCE = Path('/private/tmp/carry-cleanup-probe-retry-proposal-20261030/candidate')
SELECTED = ['Controls.'+name for name in ('test_total_deadline_stops_and_cleans','test_signal_cancellation_cleans',
    'test_sigint_cleans','test_dead_leader_descendant_visible_to_real_group_inventory')]
TRACE_CAP, RAW_CAP = 640*1024, 128*1024
original_popen, original_killpg = subprocess.Popen, os.killpg
owned, identities, faults = {}, {}, []
members, test_fixtures, outcomes = {}, {}, {}
active_test=None
observers=[]
outer_pgid=os.getpgrp()
trace_bytes = 0
started = time.monotonic()

def emit(kind, **data):
    # Observation errors never replace an original call's result or exception.
    global trace_bytes
    try:
        line = (json.dumps(dict(event=kind, monotonic=time.monotonic(), **data), sort_keys=True)+'\n').encode()
        if trace_bytes + len(line) > TRACE_CAP:
            if 'trace-cap' not in faults: faults.append('trace-cap')
            return
        with (HERE/'trace.jsonl').open('ab', buffering=0) as out:
            written=out.write(line)
            trace_bytes += written
            os.fsync(out.fileno())
        if written!=len(line) and len(faults)<32: faults.append('trace-partial-write')
    except BaseException as exc:
        if len(faults)<32: faults.append('telemetry:'+type(exc).__name__)

def error(exc):
    return dict(type=type(exc).__name__, errno=getattr(exc,'errno',None), text=str(exc)[:512])

def inventory(where):
    # No signals, no environment/argument dump, no Popen monkeypatch recursion.
    # System rows are transient; retain only exact known fixture group rows.
    command=['/bin/ps','-axo','pid=,pgid=,uid=,lstart=,stat=,comm=']
    p=None; observer=None; data=bytearray(); complete=False; rows=[]; problem=None
    try:
        if len(observers)>=96: raise RuntimeError('observer metadata count cap')
        p=original_popen(command, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
        observer=dict(pid=p.pid,expected_parent_group=outer_pgid,observed_pgid=None,exit=None,reaped=False)
        observers.append((p,observer))
        observer['observed_pgid']=os.getpgid(p.pid)
        if observer['observed_pgid']!=outer_pgid: raise RuntimeError('ps observer group mismatch')
        os.set_blocking(p.stdout.fileno(),False)
        with selectors.DefaultSelector() as sel:
            sel.register(p.stdout, selectors.EVENT_READ)
            cutoff=time.monotonic()+0.75
            while time.monotonic()<cutoff:
                if not sel.select(max(0,cutoff-time.monotonic())): break
                chunk=os.read(p.stdout.fileno(), min(65536,256*1024+1-len(data)))
                if not chunk: complete=True; break
                data.extend(chunk)
                if len(data)>256*1024: raise RuntimeError('inventory transient-byte cap')
        if not complete: raise RuntimeError('inventory observation deadline')
        rc=p.wait(timeout=0.1)
        observer.update(exit=rc,reaped=True)
        if rc: raise RuntimeError('ps exit '+str(rc))
        for line in data.decode('utf-8','strict').splitlines():
            parts=line.split(None,9)
            if len(parts)<10: raise RuntimeError('unparseable ps inventory')
            pid,pgid,uid=map(int,parts[:3])
            if pid in owned and pgid!=pid:
                if len(faults)<32: faults.append('fixture-leader-group-mismatch')
                emit('identity-fault',pid=pid,pgid=pgid,uid=uid,reason='fixture-leader-group-mismatch')
                continue
            if pgid in owned:
                rows.append(dict(pid=pid,pgid=pgid,uid=uid,starttime=' '.join(parts[3:8]),state=parts[8],comm=parts[9][:256]))
        if len(rows)>32:
            rows=rows[:32]
            raise RuntimeError('owned inventory row cap')
        for row in rows:
            if row['uid']!=os.getuid():
                if len(faults)<32: faults.append('fixture-member-uid-mismatch')
                continue
            prior=members.get(row['pid'])
            identity=lambda item:tuple(item[key] for key in ('pid','pgid','uid','starttime'))
            if prior is not None and identity(prior)!=identity(row):
                if len(faults)<32: faults.append('fixture-member-identity-mismatch')
                continue
            if len(members)>=128 and row['pid'] not in members: raise RuntimeError('member identity cap')
            members.setdefault(row['pid'],row)
            if row['pid'] in owned and row['pgid']==row['pid'] and row['uid']==os.getuid():
                identities.setdefault(row['pid'],row)
    except BaseException as exc:
        complete=False; problem=error(exc)
        if len(faults)<32: faults.append('inventory:'+where)
    finally:
        if p is not None:
            try:
                if p.stdout: p.stdout.close()
            except BaseException as exc:
                complete=False; problem=error(exc)
                if len(faults)<32: faults.append('inventory-close:'+where)
            # Never terminate an observer process. An incomplete observer is failure.
            try:
                rc=p.wait(timeout=0.1)
                if observer is not None: observer.update(exit=rc,reaped=True)
            except BaseException as exc:
                if observer is not None: observer['wait_error']=error(exc)
    emit('inventory', where=where, complete=complete, rows=rows, error=problem,observer=observer)
    return complete,rows

def popen(*args, **kwargs):
    command=args[0] if args else kwargs.get('args')
    fixture=(isinstance(command,(list,tuple)) and len(command)==3 and command[0]==sys.executable and command[1]=='-c')
    body=command[2] if fixture else ''
    method=active_test._testMethodName if active_test is not None else None
    allowed={'test_total_deadline_stops_and_cleans':'import time;time.sleep(10)',
        'test_signal_cancellation_cleans':'import os,signal,time;os.kill(os.getppid(),signal.SIGTERM);time.sleep(10)',
        'test_sigint_cleans':'import os,signal,time;os.kill(os.getppid(),signal.SIGINT);time.sleep(10)'}
    if fixture and method=='test_dead_leader_descendant_visible_to_real_group_inventory':
        allowed[method]=("import os,time;from pathlib import Path\n"
            "child=os.fork()\n"
            "if child==0:\n time.sleep(5);os._exit(0)\n"
            "Path("+repr(str(active_test.path/'descendant.pid'))+").write_text(str(child));os._exit(0)\n")
    command_record=dict(argv=[str(command[0]),'-c',str(body)[:2048]],body_chars=len(body),
        body_sha256=hashlib.sha256(body.encode()).hexdigest(),test=method) if fixture else {}
    try: p=original_popen(*args,**kwargs)
    except BaseException as exc:
        if fixture: emit('Popen.original', **command_record, outcome='error', error=error(exc))
        raise
    if fixture:
        # Original outcome is durably recorded before any extra OS observation.
        emit('Popen.original', **command_record, pid=p.pid, outcome='returned',
             kwargs={k:('fd:'+str(v.fileno()) if hasattr(v,'fileno') else str(v) if isinstance(v,Path) else v) for k,v in kwargs.items() if k!='env'},
             env_keys=sorted(kwargs.get('env',{})))
        if body!=allowed.get(method) or p.pid in owned:
            if len(faults)<32: faults.append('unexpected-fixture-body' if body!=allowed.get(method) else 'duplicate-fixture-pid')
            return p
        owned[p.pid]=p
        test_fixtures.setdefault(method,[]).append(p.pid)
        original_poll=p.poll
        def poll(*poll_args,**poll_kwargs):
            try: value=original_poll(*poll_args,**poll_kwargs)
            except BaseException as exc:
                emit('poll.original',pid=p.pid,args=poll_args,kwargs=poll_kwargs,outcome='error',error=error(exc))
                raise
            emit('poll.original',pid=p.pid,args=poll_args,kwargs=poll_kwargs,outcome='returned',value=value)
            return value
        p.poll=poll
        inventory('after-fixture-Popen')
    return p

def killpg(*args,**kwargs):
    try: value=original_killpg(*args,**kwargs)
    except BaseException as exc:
        emit('killpg.original',args=list(args),kwargs=kwargs,outcome='error',error=error(exc))
        raise
    emit('killpg.original',args=list(args),kwargs=kwargs,outcome='returned',value=value)
    return value

class BoundedRaw:
    def __init__(self): self.size=0
    def write(self,text):
        raw=text.encode('utf-8','replace'); remain=RAW_CAP-self.size
        if len(raw)>remain and 'raw-cap' not in faults: faults.append('raw-cap')
        try:
            with (HERE/'unittest.raw').open('ab',buffering=0) as out:
                written=out.write(raw[:remain])
                self.size+=written
                os.fsync(out.fileno())
            if written!=min(len(raw),remain) and len(faults)<32: faults.append('raw-partial-write')
        except BaseException as exc:
            if len(faults)<32: faults.append('raw-write:'+type(exc).__name__)
    def flush(self): pass

class TraceResult(unittest.TextTestResult):
    def startTest(self,test):
        global active_test
        super().startTest(test);active_test=test
        emit('test-start',test=test._testMethodName)
    def addSuccess(self,test):
        super().addSuccess(test);outcomes[test._testMethodName]='PASS'
    def addFailure(self,test,err):
        super().addFailure(test,err);outcomes[test._testMethodName]='FAIL'
    def addError(self,test,err):
        super().addError(test,err);outcomes[test._testMethodName]='ERROR'
    def stopTest(self,test):
        global active_test
        super().stopTest(test)
        emit('test-end',test=test._testMethodName,original_outcome=outcomes.get(test._testMethodName,'UNAVAILABLE'))
        inventory('after-test:'+test._testMethodName);active_test=None

def main():
    if any((HERE/name).exists() for name in ('trace.jsonl','unittest.raw','summary.json')):
        print('single-use diagnostic output already exists; preserving previous evidence',file=sys.stderr)
        return 2
    pins=json.loads((HERE/'dependencies.json').read_text())
    for name,record in pins.items():
        path=Path(name)
        if path.stat().st_size!=record['bytes'] or hashlib.sha256(path.read_bytes()).hexdigest()!=record['sha256']:
            raise RuntimeError('dependency changed: '+name)
    if sys.argv[1:]!=['--real-group-liveness']+SELECTED: raise RuntimeError('exact selected argv required')
    emit('invocation',argv=sys.argv,python=sys.executable,dependencies=pins,
         limits=dict(trace=TRACE_CAP,raw=RAW_CAP,data=16*1024**2,parent_runtime_seconds=60),
         caveat='observer timing can change scheduling; no original incident cause or native launch qualification')
    sys.path.insert(0,str(SOURCE))
    spec=importlib.util.spec_from_file_location('original_controls',SOURCE/'test_controls.py')
    module=importlib.util.module_from_spec(spec);spec.loader.exec_module(module)
    monitor=module.r.monitor
    old_stop,old_probe=monitor.stop_group,monitor.probe
    def stop(proc):
        inventory('before-stop_group')
        try: value=old_stop(proc)
        except BaseException as exc:
            emit('stop_group.original',pid=proc.pid,outcome='error',error=error(exc))
            inventory('after-stop_group-error');raise
        emit('stop_group.original',pid=proc.pid,outcome='returned')
        inventory('after-stop_group-return');return value
    def probe(*a,**k):
        try: value=old_probe(*a,**k)
        except BaseException as exc:
            emit('probe.original',args=a,kwargs=k,outcome='error',error=error(exc));raise
        emit('probe.original',args=a,kwargs=k,outcome='returned',bytes=len(value.encode()))
        try:
            if a==([str(monitor.PS),'-axo','pid=,pgid=,rss=,comm='],) and not k:
                rows=[row for row in monitor.parse_processes(value) if row['pgid'] in owned]
                bounded=[dict(row,executable=row['executable'][:256]) for row in rows[:32]]
                emit('probe.original-owned-rows',runner_pid=os.getpid(),runner_pgid=os.getpgrp(),
                    complete=len(rows)<=32,rows=bounded)
                if len(rows)>32: raise RuntimeError('original probe owned row cap')
                if any(row['pid']!=row['pgid'] and row['pid'] not in members for row in rows):
                    inventory('original-probe-nonleader-visible')
        except BaseException as exc:
            if len(faults)<32: faults.append('original-probe-observation:'+type(exc).__name__)
            emit('probe.observation-error',error=error(exc))
        return value
    subprocess.Popen=popen;os.killpg=killpg;monitor.stop_group=stop;monitor.probe=probe
    result=None; original_exit=2;final_complete=False;final_rows=[]
    try:
        suite=unittest.TestSuite([module.Controls(name.split('.',1)[1]) for name in SELECTED])
        result=unittest.TextTestRunner(stream=BoundedRaw(),verbosity=2,resultclass=TraceResult).run(suite)
        original_exit=0 if result.wasSuccessful() else 1
        emit('original-unittest-outcome',exit=original_exit,run=result.testsRun,failures=len(result.failures),errors=len(result.errors))
    finally:
        subprocess.Popen=original_popen;os.killpg=original_killpg;monitor.stop_group=old_stop;monitor.probe=old_probe
        # Passive final observation: the original fixture already has a 10s sleep.
        # Do not add signals or report absence unless its full identity was captured.
        cutoff=min(started+45,time.monotonic()+12)
        while True:
            final_complete,final_rows=inventory('final')
            if not final_complete or not final_rows or time.monotonic()>=cutoff: break
            time.sleep(0.25)
        # Reap only already-created observers with bounded waits, never signals.
        for process,metadata in observers:
            if not metadata['reaped']:
                try: metadata.update(exit=process.wait(timeout=0.1),reaped=True)
                except BaseException as exc: metadata['wait_error']=error(exc)
        observer_complete=all(m['reaped'] and m['observed_pgid']==outer_pgid for _,m in observers)
        test_complete=(set(outcomes)=={name.split('.',1)[1] for name in SELECTED} and
            all(len(test_fixtures.get(name.split('.',1)[1],[]))==1 for name in SELECTED))
        dead=test_fixtures.get('test_dead_leader_descendant_visible_to_real_group_inventory',[])
        descendant_complete=bool(dead and any(row['pgid']==dead[0] and row['pid']!=dead[0] for row in members.values()))
        telemetry=(result is not None and result.testsRun==4 and test_complete and descendant_complete and len(owned)==4 and set(owned)==set(identities) and final_complete and not final_rows and observer_complete and not faults)
        summary=dict(original_exit=original_exit,
                     original_classification=('UNAVAILABLE' if result is None else 'PASS' if original_exit==0 else 'ERROR' if result.errors else 'FAIL'),
                     fixture_identities=identities,final_inventory_complete=final_complete,final_rows=final_rows,
                     fixture_members=members,test_fixtures=test_fixtures,test_outcomes=outcomes,
                     testsRun=result.testsRun if result else None,failures=len(result.failures) if result else None,
                     errors=len(result.errors) if result else None,descendant_identity_complete=descendant_complete,
                     telemetry_complete=telemetry,observation_faults=faults,
                     observer_processes=[m for _,m in observers],observer_complete=observer_complete,outer_pgid=outer_pgid,
                     root_outer_group_final_acceptance_required=True,
                     scope='four instrumented existing OS controls only; native cases remain 0; choreography altered by observers',
                     observer_scheduling_confounded=True)
        (HERE/'summary.json').write_text(json.dumps(summary,indent=2)+'\n')
    return original_exit if telemetry and not final_rows else 2

if __name__=='__main__':
    try: sys.exit(main())
    except Exception as exc:
        emit('wrapper-error',error=error(exc));raise
