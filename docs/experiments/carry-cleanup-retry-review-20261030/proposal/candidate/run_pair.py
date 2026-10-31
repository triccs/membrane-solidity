#!/usr/bin/env python3
"""Review-only paired Standard JSON experiment. No compiler is run without --execute."""
import argparse
import fcntl
import hashlib
import json
import math
import os
from pathlib import Path
import re
import selectors
import shutil
import signal
import subprocess
import sys
import time
import types
sys.dont_write_bytecode=True

ROOT = Path(__file__).resolve().parent
def authenticated_module(name, filename, expected):
    path=ROOT/filename
    if path.is_symlink() or not path.is_file() or path.stat().st_size>1024*1024:
        raise RuntimeError('unsafe dependency '+filename)
    with path.open('rb') as source:data=source.read(1024*1024+1)
    if len(data)>1024*1024 or hashlib.sha256(data).hexdigest()!=expected:
        raise RuntimeError('dependency SHA mismatch '+filename)
    module=types.ModuleType(name);module.__file__=str(path)
    exec(compile(data,str(path),'exec'),module.__dict__)
    return module
monitor=authenticated_module('frozen_monitor','monitor.py','b5d55f0e99f2c84668f8c5de4cac61e47924da14c432576f0c6374f2b42f2a4b')
helper=authenticated_module('frozen_historical_helper','historical-helper.py','68dd3b6f654615563dc3c9c113ca6354340766ef1caf9192898e88bc6cc7a9de')
keccak256=authenticated_module('frozen_keccak','keccak.py','0b4cd00d170aa486e9a6c4f8fd93dcd2b3538baa0baa02c361b2bf30d68c3771').keccak256
FLOOR = 2*1024**3
TOTAL_CAP = 256*1024**2
STDOUT_CAP = 64*1024**2
STDERR_CAP = 8*1024**2
INPUT_CAP = 16*1024**2
TOTAL_SECONDS = 600
ACCEPTED_RECEIPT = False
LEDGER = 'contracts/vaults/CuratorCarryLedger.sol'
FACET = 'contracts/vaults/CuratorIncentiveFacet.sol'
TARGETS = {LEDGER:'CuratorCarryLedger', FACET:'CuratorIncentiveFacet'}
FIELDS = ['abi','metadata','evm.bytecode.object','evm.bytecode.linkReferences',
          'evm.bytecode.sourceMap','evm.deployedBytecode.object',
          'evm.deployedBytecode.linkReferences','evm.deployedBytecode.immutableReferences',
          'evm.deployedBytecode.sourceMap','evm.methodIdentifiers','storageLayout','ir','irOptimized']

def need(condition, text):
    if not condition: raise RuntimeError(text)

def sha(data): return hashlib.sha256(data).hexdigest()

def executable_identity(path):
    need(path.is_file() and not path.is_symlink(),'executable missing/nonregular/symlink')
    size=path.stat().st_size;need(size<=256*1024**2,'executable byte bound')
    digest=hashlib.sha256();count=0
    with path.open('rb') as f:
        for chunk in iter(lambda:f.read(65536),b''):
            count+=len(chunk);need(count<=256*1024**2,'executable grew');digest.update(chunk)
    need(count==size,'executable changed during hash')
    return count,digest.hexdigest()

def read(path, cap=INPUT_CAP):
    need(path.is_file() and not path.is_symlink(), 'missing/nonregular/symlink input: '+str(path))
    need(path.stat().st_size <= cap, 'input byte cap: '+str(path))
    with path.open('rb') as f: data=f.read(cap+1)
    need(len(data)<=cap, 'input grew past cap: '+str(path))
    return data

def unique(pairs):
    result={}
    for k,v in pairs:
        need(k not in result,'duplicate JSON key: '+k);result[k]=v
    return result

def parse(data):
    def reject_constant(value):raise ValueError('non-JSON numeric constant '+value)
    def finite_float(value):
        number=float(value)
        if not math.isfinite(number):raise ValueError('non-finite JSON numeric value')
        return number
    try:
        return json.loads(data,object_pairs_hook=unique,parse_constant=reject_constant,parse_float=finite_float)
    except (ValueError,OverflowError) as exc:
        raise RuntimeError('invalid JSON number or syntax: '+str(exc)[:256]) from exc

def disk_check():
    need(shutil.disk_usage('/System/Volumes/Data').free >= FLOOR,'aggregate Data free-space floor below 2 GiB')

def package_bytes():
    return sum(p.stat().st_size for p in ROOT.rglob('*') if p.is_file())

def bounded_write(path, data, cap):
    need(len(data)<=cap,'write file cap exceeded')
    need(package_bytes()+len(data)<=TOTAL_CAP,'experiment aggregate byte cap exceeded')
    disk_check()
    with path.open('xb') as f: f.write(data)
    disk_check()

def json_write(path, value):
    bounded_write(path,(json.dumps(value,indent=2,sort_keys=True)+'\n').encode(),8*1024**2)

def current_head(repo):
    git=repo/'.git'
    if git.is_file(): git=(repo/git.read_text().strip().split(': ',1)[1]).resolve()
    head=(git/'HEAD').read_text().strip()
    if head.startswith('ref: '):
        ref=head[5:]; path=git/ref
        if not path.exists() and (git/'commondir').exists(): path=(git/(git/'commondir').read_text().strip()/ref).resolve()
        if path.exists(): return path.read_text().strip()
        common=(git/(git/'commondir').read_text().strip()).resolve() if (git/'commondir').exists() else git
        for line in (common/'packed-refs').read_text().splitlines():
            if line.endswith(' '+ref): return line.split()[0]
        raise RuntimeError('unresolved source HEAD')
    return head

def verify(plan_sha):
    plan_bytes=read(ROOT/'PLAN.json'); need(sha(plan_bytes)==plan_sha,'plan SHA mismatch')
    p=parse(plan_bytes)
    need(current_head(Path(p['source_root']))==p['source_head'],'source HEAD drift')
    total=0
    for name, pin in p['package_files'].items():
        data=read(ROOT/name); total+=len(data)
        need(len(data)==pin['bytes'] and sha(data)==pin['sha256'],'frozen package drift: '+name)
    for item in p['origin_pins']:
        data=read(Path(item['path']))
        need(len(data)==item['bytes'] and sha(data)==item['sha256'],'origin pin drift: '+item['path'])
    for item in p['executables']:
        size,digest=executable_identity(Path(item['path']))
        need(size==item['bytes'] and digest==item['sha256'],'executable drift: '+item['path'])
    a=parse(read(ROOT/'original.input.json'));b=parse(read(ROOT/'candidate.input.json'))
    need(a['settings']==b['settings']==p['settings'],'paired settings mismatch')
    need(len(a['sources'])==len(b['sources'])==126,'source count')
    need(sorted(a['sources'])==sorted(b['sources']),'source key mismatch')
    differences=[k for k in a['sources'] if a['sources'][k]!=b['sources'][k]]
    need(differences==[LEDGER],'only Ledger source may differ')
    need('compilationTarget' not in a['settings'],'metadata-only compilationTarget leaked')
    need(p['bounds']=={'disk_free_floor_bytes':FLOOR,'aggregate_package_bytes':TOTAL_CAP,
        'stdout_bytes_each':STDOUT_CAP,'stderr_bytes_each':STDERR_CAP,'input_bytes_each':INPUT_CAP,
        'paired_seconds':TOTAL_SECONDS,'owned_group_rss_bytes':2*1024**3,
        'prelaunch_free_memory_percent':25,'live_free_memory_percent':15},'bounds drift')
    need(package_bytes()<=TOTAL_CAP,'package cap exceeded')
    disk_check()
    return p

def deadline_check(deadline):
    sampled=time.monotonic()
    need(sampled<deadline,'600-second paired wall deadline exceeded')
    return sampled

def sample_package(report):
    size=package_bytes()
    report['last_package_bytes']=size
    report['peak_package_bytes']=max(report.get('peak_package_bytes',0),size)
    need(size<=TOTAL_CAP,'sampled aggregate package/TMPDIR byte cap exceeded')

def resources(report, cancellation, deadline, prelaunch=False, pgid=None):
    cancellation.check(); deadline_check(deadline)
    monitor.snapshot(report,prelaunch=prelaunch,pgid=pgid)
    sample_package(report);disk_check(); deadline_check(deadline); cancellation.check()

def group_gone(proc):
    rows=monitor.parse_processes(monitor.probe([str(monitor.PS),'-axo','pid=,pgid=,rss=,comm=']))
    need(not any(row['pgid']==proc.pid for row in rows),'owned group remains after cleanup')

def execute_one(command, input_path, run, label, report, cancellation, deadline):
    """Only compiler child has stdin file; stdout/stderr are bounded nonblocking pipes."""
    resources(report,cancellation,deadline,prelaunch=True)
    phase={'label':label,'command':command,'started':False,'stdin_sha256':sha(read(input_path))}
    report['phases'].append(phase)
    proc=None; sel=selectors.DefaultSelector(); counts={'stdout':0,'stderr':0}; handles={}
    try:
        for stream in counts:
            disk_check();handles[stream]=(run/(label+'.'+stream)).open('xb');disk_check()
        with input_path.open('rb') as stdin:
            cancellation.check(); cancellation.defer()
            try:
                proc=subprocess.Popen(command,cwd=run,env={'PATH':'/usr/bin:/bin','LANG':'C','LC_ALL':'C',
                    'HOME':str(run),'TMPDIR':str(run)},stdin=stdin,stdout=subprocess.PIPE,
                    stderr=subprocess.PIPE,start_new_session=True,close_fds=True)
                phase.update(started=True,process_group=proc.pid)
            finally: cancellation.resume(check=False)
            cancellation.check()
            for name,stream in [('stdout',proc.stdout),('stderr',proc.stderr)]:
                os.set_blocking(stream.fileno(),False);sel.register(stream,selectors.EVENT_READ,name)
            while sel.get_map() or proc.poll() is None:
                resources(report,cancellation,deadline,pgid=proc.pid)
                for key,_ in sel.select(min(0.2,max(0,deadline-time.monotonic()))):
                    data=os.read(key.fileobj.fileno(),65536)
                    if not data: sel.unregister(key.fileobj);key.fileobj.close();continue
                    name=key.data;cap=STDOUT_CAP if name=='stdout' else STDERR_CAP
                    need(counts[name]+len(data)<=cap,name+' byte cap exceeded')
                    need(package_bytes()+len(data)<=TOTAL_CAP,'aggregate byte cap exceeded')
                    disk_check();handles[name].write(data);handles[name].flush();disk_check()
                    counts[name]+=len(data)
            phase['exit_code']=proc.wait(timeout=1)
            group_gone(proc);phase['owned_group_gone']=True
            resources(report,cancellation,deadline,prelaunch=True)
    except BaseException as exc:
        phase['interrupted_by']=type(exc).__name__+': '+str(exc)
        if proc is not None:
            cancellation.defer()
            try:
                monitor.stop_group(proc);group_gone(proc);phase['owned_group_gone']=True
            finally:
                phase['exit_code']=proc.poll();cancellation.resume(check=False)
        raise
    finally:
        sel.close()
        for handle in handles.values(): handle.close()
        for name in handles:
            path=run/(label+'.'+name)
            phase[name+'_bytes']=path.stat().st_size
            phase[name+'_sha256']=sha(read(path,STDOUT_CAP if name=='stdout' else STDERR_CAP))
    return phase

def nested(value, dotted):
    for name in dotted.split('.'):
        need(isinstance(value,dict) and name in value,'missing expected output field '+dotted)
        value=value[name]
    return value

def references_complete(refs, length):
    need(isinstance(refs,dict),'reference map must be object')
    def visit(value):
        if isinstance(value,dict):
            for child in value.values(): visit(child)
        elif isinstance(value,list):
            for entry in value:
                need(isinstance(entry,dict) and set(entry)=={'start','length'},'malformed reference entry')
                need(type(entry['start']) is int and type(entry['length']) is int and entry['start']>=0 and entry['length']>0 and entry['start']+entry['length']<=length,'reference outside template')
        else: need(False,'malformed reference map')
    visit(refs)

def source_map_complete(text):
    need(isinstance(text,str) and text,'missing source map')
    for segment in text.split(';'):
        parts=segment.split(':');need(len(parts)<=5,'malformed source map segment')
        for i,item in enumerate(parts):
            if not item:continue
            if i==3:need(item in ('i','o','-'),'source map jump')
            else:need(re.fullmatch(r'-?\d+',item) is not None,'source map number')

def validate_output(path,input_path):
    out=parse(read(path,STDOUT_CAP)); inp=parse(read(input_path))
    errors=out.get('errors',[])
    need(isinstance(errors,list),'malformed compiler errors')
    rejects=[x for x in errors if x.get('severity')=='error']
    need(not rejects,'compiler rejected input: '+json.dumps(rejects)[:4096])
    need(set(out.get('sources',{}))==set(inp['sources']),'missing/unexpected source ASTs')
    ids=[]
    for source, entry in out['sources'].items():
        need(isinstance(entry.get('id'),int),'source id missing');ids.append(entry['id'])
        ast=entry.get('ast',{})
        need(ast.get('nodeType')=='SourceUnit' and ast.get('absolutePath')==source,'AST source identity mismatch')
        need(isinstance(ast.get('nodes'),list) and isinstance(ast.get('id'),int),'AST structure incomplete')
        need(re.fullmatch(r'\d+:\d+:\d+',ast.get('src','')) is not None,'AST source span missing')
        span_start,span_len,span_id=map(int,ast['src'].split(':'))
        need(span_id==entry['id'] and span_start+span_len<=len(inp['sources'][source]['content'].encode()),'AST source byte span mismatch')
    need(len(ids)==len(set(ids)),'source ids not unique')
    need(set(out.get('contracts',{}))==set(TARGETS),'unexpected/missing contract output source keys')
    result={'errors':errors,'source_count':len(ids),'targets':{}}
    for source,name in TARGETS.items():
        need(set(out['contracts'][source])=={name},'unexpected contract outputs')
        artifact=out['contracts'][source][name]
        for field in FIELDS: nested(artifact,field)
        need(isinstance(artifact['abi'],list) and isinstance(artifact['storageLayout'],dict),'ABI/storage output malformed')
        need(isinstance(artifact['evm']['methodIdentifiers'],dict),'methodIdentifiers malformed')
        need(isinstance(artifact['ir'],str) and artifact['ir'].strip() and isinstance(artifact['irOptimized'],str) and artifact['irOptimized'].strip(),'empty IR output')
        metadata=parse(artifact['metadata'])
        need(metadata['compiler']['version']=='0.8.28+commit.7893614a','compiler metadata version mismatch')
        settings=dict(metadata['settings']);need(settings.pop('compilationTarget')=={source:name},'metadata compilationTarget mismatch')
        expected_settings={k:v for k,v in inp['settings'].items() if k!='outputSelection'}
        need(settings==expected_settings,'metadata settings differ from controlled settings')
        need(metadata['output']['abi']==artifact['abi'],'metadata/ABI mismatch')
        for key,pin in metadata['sources'].items():
            need(key in inp['sources'],'metadata references unknown source')
            need(pin.get('keccak256')=='0x'+keccak256(inp['sources'][key]['content'].encode()),'metadata source keccak mismatch: '+key)
        need(source in metadata['sources'],'target source missing from metadata')
        objects={}
        for which in ('bytecode','deployedBytecode'):
            evm=artifact['evm'][which];obj=evm['object']
            need(isinstance(obj,str) and len(obj)>0 and len(obj)%2==0,'empty/odd object')
            # Unlinked placeholders are valid templates; never call these installed runtime.
            need(re.fullmatch(r'(?:[0-9a-fA-F]|_|\$)+',obj) is not None,'invalid object text')
            need(isinstance(evm['linkReferences'],dict) and isinstance(evm['sourceMap'],str),'references/sourceMap malformed')
            references_complete(evm['linkReferences'],len(obj)//2)
            # Via-IR maps may name generated Yul sources not requested separately.
            # The field and segment syntax are complete; source-ID attribution is retained, not inferred.
            source_map_complete(evm['sourceMap'])
            objects[which]={'sha256':sha(obj.encode()),'template_bytes':len(obj)//2,'object':obj}
        need(isinstance(artifact['evm']['deployedBytecode']['immutableReferences'],dict),'immutable refs malformed')
        references_complete(artifact['evm']['deployedBytecode']['immutableReferences'],len(artifact['evm']['deployedBytecode']['object'])//2)
        result['targets'][name]={'metadata_sha256':sha(artifact['metadata'].encode()),'objects':objects}
    return result

def compare_saved(results, plan):
    equality={}; deltas={}
    for label in ('original','candidate'):
        equality[label]={}
        for name,which in [('CuratorCarryLedger','ledger_artifact'),('CuratorIncentiveFacet','facet_artifact')]:
            saved=parse(read(ROOT/plan['saved_artifacts'][label][which]))
            equality[label][name]={}
            for field in ('bytecode','deployedBytecode'):
                fresh=results[label]['targets'][name]['objects'][field]['object']
                old=saved[field]['object']; old=old[2:] if old.startswith('0x') else old
                equality[label][name][field]=(fresh==old)
    for name in TARGETS.values():
        deltas[name]={field:results['candidate']['targets'][name]['objects'][field]['template_bytes']-
            results['original']['targets'][name]['objects'][field]['template_bytes'] for field in ('bytecode','deployedBytecode')}
    return {'fresh_pair_complete':'PASS','exact_saved_object_match': 'PASS' if all(v for a in equality.values() for b in a.values() for v in b.values()) else 'REFUTED',
        'saved_object_equalities':equality,'facet_runtime_plus_598': 'PASS' if deltas['CuratorIncentiveFacet']['deployedBytecode']==598 else 'REFUTED',
        'template_byte_deltas':deltas}

def compile_pair(p, plan_sha, run, report, cancellation, deadline):
    results={}
    for label in ('original','candidate'):
        verify(plan_sha);deadline_check(deadline);cancellation.check()
        phase=execute_one([p['compiler'],'--standard-json'],ROOT/(label+'.input.json'),run,label,report,cancellation,deadline)
        results[label]=validate_output(run/(label+'.stdout'),ROOT/(label+'.input.json'))
        need(phase['exit_code']==0,'compiler nonzero exit')
        deadline_check(deadline);cancellation.check()
    return results

HYPOTHESIS_KEYS=('fresh_pair_complete','exact_saved_object_match','facet_runtime_plus_598')

def compare_pair(results,plan,report,cancellation,deadline):
    deadline_check(deadline);cancellation.check()
    comparison=compare_saved(results,plan)
    report['comparison_observations']={key:comparison[key] for key in ('saved_object_equalities','template_byte_deltas')}
    deadline_check(deadline);cancellation.check()
    return {key:comparison[key] for key in HYPOTHESIS_KEYS}

def invalidate_hypotheses(report):
    observed=bool(report.get('comparison_observations')) or any(phase.get('started') for phase in report.get('phases',[]))
    report['hypotheses']={key:'INCONCLUSIVE' if observed else 'NOT_RUN' for key in HYPOTHESIS_KEYS}

def verify_all_groups(report):
    rows=monitor.parse_processes(monitor.probe([str(monitor.PS),'-axo','pid=,pgid=,rss=,comm=']))
    groups={phase['process_group'] for phase in report['phases'] if phase.get('started')}
    need(not any(row['pgid'] in groups for row in rows),'owned group remains at final seal')
    need(all(phase.get('owned_group_gone') for phase in report['phases'] if phase.get('started')),'cleanup was not verified for each launched group')

def finalize_terminal(report,plan_sha,cancellation,deadline,proposed_hypotheses):
    """Prepare terminal claims; success remains unaccepted until atomic receipt publication."""
    failures=[]
    cancelled=report.get('status')=='CANCELLED'
    def fail(stage,exc):
        nonlocal cancelled
        failures.append({'stage':stage,'error':type(exc).__name__+': '+str(exc)})
        cancelled=cancelled or isinstance(exc,(monitor.Cancelled,KeyboardInterrupt))
    try:
        verify(plan_sha);report['post_pins_verified']=True
    except BaseException as exc:
        report['post_pins_verified']=False;report['post_pin_error']=str(exc);fail('post_pins',exc)
    try:
        deadline_check(deadline);cancellation.check();sample_package(report);disk_check()
    except BaseException as exc:fail('post_pin_deadline_or_cancellation_or_bounds',exc)
    try:
        verify_all_groups(report);report['all_owned_groups_gone']=True
    except BaseException as exc:
        report['all_owned_groups_gone']=False;report['cleanup_error']=str(exc);fail('all_groups_gone',exc)
    # Keep cancellation active while the bounded pending receipt is serialized/written.
    report['cancellation_sealed']=False
    accepted_at=None
    try:accepted_at=deadline_check(deadline)
    except BaseException as exc:fail('pre_receipt_deadline',exc)
    if proposed_hypotheses is not None and not failures and not cancelled and report.get('status')=='PENDING_TERMINAL_AUTHENTICATION' and report['post_pins_verified'] and report['all_owned_groups_gone']:
        report['status']='READY_FOR_RECEIPT_PUBLICATION'
        ready={key:proposed_hypotheses[key] for key in HYPOTHESIS_KEYS}
    else:
        report['status']='CANCELLED' if cancelled else 'INCONCLUSIVE'
        ready=None
    invalidate_hypotheses(report)
    report['terminal_failures']=failures
    report['elapsed_seconds']=TOTAL_SECONDS-(deadline-(accepted_at if ready is not None else time.monotonic()))
    return ready

def receipt_bytes(record):
    return (json.dumps(record,indent=2,sort_keys=True,allow_nan=False)+'\n').encode()

def publish_result(run,report,plan_sha,cancellation,deadline,ready):
    """RESULT.json rename is the sole acceptance commit; pending bytes are never accepted."""
    global ACCEPTED_RECEIPT
    pending=run/'RESULT.pending.json';final=run/'RESULT.json'
    try:
        need(not final.exists() and not pending.exists(),'receipt path already exists')
        if ready is None:
            json_write(final,report)
            return False
        success=dict(report,status='COMPLETE_FRESH_PAIR',hypotheses=dict(ready),cancellation_sealed=True,signal_at_seal=None,
            receipt_acceptance_boundary='Only atomic rename RESULT.pending.json to RESULT.json accepts this success. All bounds, postwrite disk, pins, groups, deadline and cancellation checks precede rename. No fallible checks follow acceptance.',
            receipt_timing_scope='elapsed_seconds describes terminal preparation; receipt serialization/write are separately checked against the same deadline before acceptance.')
        bounded_write(pending,receipt_bytes(success),8*1024**2)
        # Serialization/write/postwrite failure cannot leave an accepted PASS receipt.
        # Revalidate after potentially slow receipt I/O, then check the one shared deadline.
        verify(plan_sha);verify_all_groups(report);sample_package(report);disk_check()
        deadline_check(deadline);cancellation.check()
        signal_at_seal=cancellation.seal()
        report['cancellation_sealed']=True;report['signal_at_seal']=signal_at_seal
        if signal_at_seal is not None:raise monitor.Cancelled(signal_at_seal)
        deadline_check(deadline)
        os.replace(pending,final)
        ACCEPTED_RECEIPT=True
        report.clear();report.update(success)
        return True
    except BaseException as exc:
        if ACCEPTED_RECEIPT:return True
        report['status']='CANCELLED' if isinstance(exc,(monitor.Cancelled,KeyboardInterrupt)) or report.get('status')=='CANCELLED' else 'INCONCLUSIVE'
        invalidate_hypotheses(report)
        report['receipt_publication_failure']=type(exc).__name__+': '+str(exc)
        try:pending.unlink(missing_ok=True)
        except BaseException as cleanup:report['pending_cleanup_failure']=type(cleanup).__name__+': '+str(cleanup)
        # A failure receipt may be unavailable under the same disk/write failure.
        # It never contains authenticated PASS labels. Existing accepted files are not touched.
        if not final.exists():
            try:json_write(final,report)
            except BaseException as persistence:report['failure_receipt_unavailable']=type(persistence).__name__+': '+str(persistence)
        return False

def main():
    ap=argparse.ArgumentParser();ap.add_argument('--plan-sha256',required=True)
    mode=ap.add_mutually_exclusive_group()
    mode.add_argument('--execute',action='store_true');mode.add_argument('--resource-preflight',action='store_true')
    ap.add_argument('--run-name')
    args=ap.parse_args();p=verify(args.plan_sha256)
    if not args.execute:
        report={'status':'PREFLIGHT_INPUTS_VERIFIED_COMPILER_NOT_RUN','plan_sha256':args.plan_sha256}
        if args.resource_preflight:
            lockfd=os.open('/private/tmp/carry-foundry-global.lock',os.O_RDWR|os.O_CREAT|os.O_NOFOLLOW,0o600)
            with os.fdopen(lockfd,'r+') as lock,monitor.CancellationGuard(report) as cancellation:
                fcntl.flock(lock,fcntl.LOCK_EX|fcntl.LOCK_NB)
                cancellation.install();helper.install_interrupt(cancellation)
                resources(report,cancellation,time.monotonic()+TOTAL_SECONDS,prelaunch=True)
                report['status']='PREFLIGHT_INPUTS_AND_RESOURCES_VERIFIED_COMPILER_NOT_RUN'
        print(json.dumps(report));return 0
    need(args.run_name and re.fullmatch(r'[a-z0-9][a-z0-9-]{0,70}',args.run_name),'safe unique --run-name required')
    # O_NOFOLLOW prevents an attacker/peer lock symlink. Keep global lock file, never unlink it.
    lockfd=os.open('/private/tmp/carry-foundry-global.lock',os.O_RDWR|os.O_CREAT|os.O_NOFOLLOW,0o600)
    with os.fdopen(lockfd,'r+') as lock:
        fcntl.flock(lock,fcntl.LOCK_EX|fcntl.LOCK_NB)
        deadline=time.monotonic()+TOTAL_SECONDS;p=verify(args.plan_sha256)
        report={'status':'INCONCLUSIVE','plan_sha256':args.plan_sha256,'phases':[],
                'hypotheses':{'fresh_pair_complete':'NOT_RUN','exact_saved_object_match':'NOT_RUN','facet_runtime_plus_598':'NOT_RUN'}}
        run=ROOT/'runs'/args.run_name;disk_check();run.mkdir(parents=True,exist_ok=False);disk_check()
        with monitor.CancellationGuard(report) as cancellation:
            cancellation.install()
            helper.install_interrupt(cancellation)
            proposed_hypotheses=None
            try:
                results=compile_pair(p,args.plan_sha256,run,report,cancellation,deadline)
                proposed_hypotheses=compare_pair(results,p,report,cancellation,deadline)
                report['status']='PENDING_TERMINAL_AUTHENTICATION'
            except BaseException as exc:
                report['stop_reason']=type(exc).__name__+': '+str(exc)
                report['status']='CANCELLED' if isinstance(exc,(monitor.Cancelled,KeyboardInterrupt)) else 'INCONCLUSIVE'
                if any(phase.get('started') for phase in report['phases']):
                    report['hypotheses']['fresh_pair_complete']='INCONCLUSIVE'
            finally:
                ready=finalize_terminal(report,args.plan_sha256,cancellation,deadline,proposed_hypotheses)
                accepted=publish_result(run,report,args.plan_sha256,cancellation,deadline,ready)
        try:os.write(1,(json.dumps({'status':report['status'],'receipt':str(run/'RESULT.json')})+'\n').encode())
        except BaseException:
            if not accepted:raise
        return 0 if accepted else 2

if __name__=='__main__':
    try: code=main()
    except BaseException as exc:
        if ACCEPTED_RECEIPT:sys.exit(0)
        print(type(exc).__name__+': '+str(exc),file=sys.stderr);sys.exit(2)
    else: sys.exit(code)
