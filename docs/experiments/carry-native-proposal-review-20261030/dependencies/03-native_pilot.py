"""One manual semantic mutant, existing immutable guarded executor. Preparation by default."""
import argparse, copy, fcntl, hashlib, importlib.util, json, os, re, shutil, sys, time, uuid
from pathlib import Path
BASE=Path('/private/tmp/carry-kswb-coverage-prep-20261030-f20dcaab/coverage_profile.py')
BASE_SHA='e08811b574ec38e26ee067eb85e801ffa55a548a22a88e22ef9dce19a8dd1116'
PLAN=BASE.parent/'FROZEN_PLAN.json'
PLAN_SHA='3dfe3b6f32dfb96f4a02f89187e22c73e3aef7818bacef3293286e73e238c2ed'
MANIFEST=Path('/private/tmp/carry-kswb-semantic-pilot-prep-20261030-f20dcaab/manifest.json')
TARGET='contracts/lib/KeeperScheduledWorkBinding.sol'
def need(ok,msg):
    if not ok:raise ValueError(msg)
def digest(p):return hashlib.sha256(Path(p).read_bytes()).hexdigest()
def enc(x):return json.dumps(x,sort_keys=True,separators=(',',':'),allow_nan=False).encode()
def bounded(p,limit=8*1024**2):
    p=Path(p);need(p.is_file() and not any(x.is_symlink() for x in (p,*p.parents)),'nonphysical file')
    need(p.stat().st_size<=limit,'oversize file');return p.read_bytes()
def pinned_json(p,h):
    raw=bounded(p);need(re.fullmatch('[a-f0-9]{64}',h or '') and hashlib.sha256(raw).hexdigest()==h,'JSON pin mismatch');return json.loads(raw)
def load_base():
    raw=bounded(BASE);need(hashlib.sha256(raw).hexdigest()==BASE_SHA,'base profile pin mismatch')
    s=importlib.util.spec_from_file_location('pilot_base',BASE);m=importlib.util.module_from_spec(s);s.loader.exec_module(m);return m

def parse_native(text,expected,roots):
    """Strict complete positive/negative outcomes, suite recaps and exact failure footer."""
    need(len(text.encode())<=16*1024**2 and '\x1b' not in text,'oversize/colored raw log')
    seen={};active=None;finished=set();footer=False;footer_suite=None;echoes=set();global_summary=False
    reverse={v:k for k,v in roots.items()}
    for line in text.splitlines():
        need(len(line.encode())<=65536,'oversize raw line')
        m=re.fullmatch(r'Ran (\d+) tests? for (.+):(\w+)',line)
        if m:
            need(not footer and active is None and m[3] in expected and m[3] not in seen,'unexpected/duplicate suite')
            need(m[2]==reverse[m[3]] and int(m[1])==len(expected[m[3]]),'suite path/count mismatch');active=m[3];seen[active]={};continue
        if line.startswith('Suite result:'):
            m=re.fullmatch(r'Suite result: (ok|FAILED)\. (\d+) passed; (\d+) failed; (\d+) skipped; finished in .+',line)
            need(m is not None and active is not None,'invalid suite recap')
            outcomes=seen[active];fails=sum(v['status']=='FAIL' for v in outcomes.values())
            need(set(outcomes)==set(expected[active]) and (int(m[2]),int(m[3]),int(m[4]))==(len(outcomes)-fails,fails,0),'suite recap/outcomes mismatch')
            need(m[1]==('FAILED' if fails else 'ok'),'suite recap verdict mismatch');finished.add(active);active=None;continue
        if line=='Failing tests:':need(not footer and active is None,'unexpected failure footer');footer=True;continue
        m=re.fullmatch(r'Encountered (\d+) failing tests? in (.+):(\w+)',line)
        if m:
            need(footer and m[3] in seen and m[2]==reverse[m[3]],'unexpected footer suite');footer_suite=m[3]
            need(int(m[1])==sum(v['status']=='FAIL' for v in seen[footer_suite].values()),'footer failure count mismatch');continue
        if line.startswith(('[PASS','[FAIL','[SKIP')):
            m=re.fullmatch(r'\[(PASS|FAIL: .+)\] (test\w+)\(.*',line)
            need(m is not None,'malformed/skipped outcome');status='PASS' if m[1]=='PASS' else 'FAIL';name=m[2]
            if footer:
                key=(footer_suite,name);need(status=='FAIL' and footer_suite in seen and name in seen[footer_suite] and key not in echoes,'unexpected/duplicate failure echo')
                need(seen[footer_suite][name]['raw']==line,'failure footer differs');echoes.add(key)
            else:
                need(active is not None and name in expected[active] and name not in seen[active],'unexpected/duplicate outcome')
                seen[active][name]={'status':status,'reason':m[1][6:] if status=='FAIL' else None,'raw':line}
            continue
        m=re.fullmatch(r'Ran (\d+) test suites? in .+: (\d+) tests? passed, (\d+) failed, (\d+) skipped \((\d+) total tests?\)',line)
        if m:
            fails=sum(v['status']=='FAIL' for suite in seen.values() for v in suite.values());total=sum(map(len,expected.values()))
            need(not global_summary and active is None and (int(m[1]),int(m[2]),int(m[3]),int(m[4]),int(m[5]))==(len(expected),total-fails,fails,0,total),'global recap mismatch');global_summary=True
    need(active is None and finished==set(expected) and set(seen)==set(expected) and global_summary,'incomplete selected outcomes')
    failures={suite+'.'+name:v for suite,rows in seen.items() for name,v in rows.items() if v['status']=='FAIL'}
    need(not footer if not failures else footer and echoes=={tuple(k.split('.',1)) for k in failures},'missing/unexpected failure footer')
    return {'outcomes':seen,'failures':failures,'total':sum(map(len,expected.values()))}

def classify(exitcode,parsed,allowed,primary):
    need(type(exitcode) is int and exitcode in (0,1),'abnormal native exit')
    fails=parsed['failures'];need((exitcode==1)==bool(fails),'exit/outcome disagreement')
    if not fails:return 'survived-manual-pilot-parent-review-required'
    need(primary in fails,'predicted detector did not fail')
    for name,row in fails.items():need(name in allowed and re.fullmatch(allowed[name],row['reason']) is not None,'unrelated/unapproved failure: '+name)
    return 'candidate-kill-parent-review-required'

def mutation(p,m,v):
    original=bounded(Path(p['files'][TARGET]['origin']));raw=bounded(v['variant_path'])
    need(m['source_commit']=='f20dcaabeac2291bd98378c9a30a8ba859dd2221' and m['source_relative_path']==TARGET,'wrong mutation source')
    need(hashlib.sha256(original).hexdigest()==m['source_sha256']==v['old_whole_file_sha256']==p['files'][TARGET]['sha256'],'wrong original target')
    need(v['before_occurrences']==1 and original.decode().count(v['before'])==1,'substitution not unique')
    need(raw==original.decode().replace(v['before'],v['after'],1).encode() and hashlib.sha256(raw).hexdigest()==v['new_whole_file_sha256'],'variant not exact substitution')
    need(len(v['before'].splitlines())==len(v['after'].splitlines())==1,'non-one-line substitution')
    q=copy.deepcopy(p);q['files'][TARGET].update(origin=v['variant_path'],bytes=len(raw),sha256=v['new_whole_file_sha256'])
    expected={k:x['sha256'] for k,x in q['files'].items()}
    need([k for k in expected if expected[k]!=p['files'][k]['sha256']]==[TARGET],'unexpected source delta');return q,expected

def validate_acceptance(a,r,p,live,receipt_path,receipt_sha):
    """Exact parent phase-only decision, never an inferred wrapper-success waiver."""
    phases=[x for x in r['phases'] if x['label']=='native-baseline'];need(len(phases)==1,'native phase ambiguous')
    expected={'format':'carry-native-baseline-phase-acceptance-v1','original_receipt_path':str(receipt_path),'original_receipt_sha256':receipt_sha,
      'source_head':p['author_identity']['current_head'],'profile_sha256':BASE_SHA,'plan_raw_sha256':PLAN_SHA,'plan_canonical_sha256':hashlib.sha256(enc(p)).hexdigest(),
      'accepted_scope':'ordinary-native-baseline-only','original_wrapper_exit_code':2,'coverage_accepted':False,'accepted_phase':phases[0],
      'selected_results_sha256':hashlib.sha256(enc(live['selected_results'])).hexdigest(),'native_compiler_identity_sha256':hashlib.sha256(enc(live['compiled_identity'])).hexdigest(),
      'native_build_info_sha256':live['compiled_identity']['build_info']['sha256'],'native_artifact_count':len(live['compiled_identity']['selected_artifacts']),
      'native_output_map_sha256':hashlib.sha256(enc(live['native_outputs'])).hexdigest(),'native_output_count':len(live['native_outputs']),
      'source_input_map_sha256':hashlib.sha256(enc(live['source_inputs'])).hexdigest(),'source_input_count':len(live['source_inputs']),
      'owned_groups_confirmed_gone':True,'terminal_cancellation_cutoff_sealed':True,
      'qualification':'Parent independently reran exact source/tool/ordinary compiler/AST/artifact proof, parsed all38 native PASS names and checked73 retained outputs and allphase log hashes. Original wrapper2 and coverage exit1 remain unchanged; no accepted coverage metric. No native job rerun.',
      'post_native_failure':'LCOV report export ENOENT; coverage compiler provenance not captured by Forge ephemeral project.'}
    need(enc(a)==enc(expected),'phase-only acceptance field mismatch')
    need(expected['native_artifact_count']==8 and expected['native_output_count']==73 and expected['source_input_count']==1250,'accepted baseline scope counts changed')
    need(type(r.get('exit_code')) is int and r['exit_code']==2 and r.get('classification')=='inconclusive','not the explicitly accepted inconclusive wrapper')
    need(r.get('error')=='ValueError: test process failed/noninteger outcome; inconclusive','original wrapper failure differs')
    coverage=[x for x in r['phases'] if x['label']=='forge-test'];need(len(coverage)==1 and type(coverage[0]['exit_code']) is int and coverage[0]['exit_code']==1,'original coverage failure differs')
    return expected

def baseline(b,p,receipt_path,receipt_sha,acceptance_path,acceptance_sha,guard):
    r=pinned_json(receipt_path,receipt_sha);run=Path(receipt_path).parent
    need(r.get('runner_sha256')==BASE_SHA and r.get('plan_sha256')==hashlib.sha256(b.encode(p)).hexdigest(),'baseline epoch mismatch')
    need(r.get('owned_groups_confirmed_gone') is True and r.get('terminal_cancellation_cutoff_sealed') is True,'baseline group/cancellation finalization incomplete')
    phases=[x for x in r['phases'] if x['label']=='native-baseline'];need(len(phases)==1 and type(phases[0]['exit_code']) is int and phases[0]['exit_code']==0,'baseline ordinary phase not green')
    need(r['native_baseline_command']==b.build_native_command(b.dependencies()[0],run/'project'),'baseline command mismatch')
    for suffix in ('stdout','stderr'):
        file=run/('native-baseline.'+suffix);bounded(file,16*1024**2);need(digest(file)==phases[0][suffix+'_sha256'],'baseline raw hash mismatch')
    parsed=parse_native((run/'native-baseline.stdout').read_text(),p['expected_suite_tests'],b.ROOTS);need(not parsed['failures'] and parsed['total']==38,'baseline not ordinary38 green')
    selected={suite:{name:row['raw'] for name,row in rows.items()} for suite,rows in parsed['outcomes'].items()}
    need(b.identical(selected,r['native_baseline_results']),'baseline selected-results receipt differs')
    expected={k:x['sha256'] for k,x in p['files'].items()};need(r['origins_before_sha256']==expected==r['origins_after_sha256'],'baseline source map mismatch')
    guard.inspect(run/'project',expected,True)
    config=json.loads(bounded(run/'config-diagnostic.stdout'))
    compiled=b.verify_outputs(run/'project',p,config,coverage=False,outdir=run/'native-out');need(b.identical(compiled,r['native_baseline_compiled_identity']),'baseline compiler identity differs')
    outputs=b.verify_native_outputs(run,r['native_outputs_before_coverage'])
    acceptance=pinned_json(acceptance_path,acceptance_sha)
    accepted=validate_acceptance(acceptance,r,p,{'selected_results':selected,'compiled_identity':compiled,'native_outputs':outputs,'source_inputs':expected},receipt_path,receipt_sha)
    coverage=[x for x in r['phases'] if x['label']=='forge-test'][0]
    for suffix in ('stdout','stderr'):
        file=run/('forge-test.'+suffix);bounded(file,16*1024**2);need(digest(file)==coverage[suffix+'_sha256'],'original coverage raw hash mismatch')
    covered=parse_native((run/'forge-test.stdout').read_text(),p['expected_suite_tests'],b.ROOTS);need(not covered['failures'] and covered['total']==38,'original coverage test outcomes differ')
    export_error='Error: failed to create file "'+str(run/'project/out/coverage.lcov')+'": No such file or directory (os error 2)'
    need(export_error in (run/'forge-test.stderr').read_text().splitlines(),'original coverage export failure differs')
    for phase in r['phases']:
        need(phase.get('started') is True,'original phase not started')
        for suffix in ('stdout','stderr'):
            file=run/(phase['label']+'.'+suffix);bounded(file,16*1024**2);need(digest(file)==phase[suffix+'_sha256'],'original phase raw hash mismatch')
        try:os.killpg(phase['process_group'],0)
        except ProcessLookupError:continue
        except OSError as exc:raise ValueError('baseline process-group absence unproven') from exc
        raise ValueError('baseline process group exists')
    return {'receipt_path':str(receipt_path),'receipt_sha256':receipt_sha,'acceptance_path':str(acceptance_path),'acceptance_sha256':acceptance_sha,'accepted_scope':accepted['accepted_scope'],'coverage_accepted':False,'original_wrapper_exit_code':r['exit_code'],'original_error':r['error'],'ordinary_results':parsed,'compiled_identity':compiled,'native_outputs':outputs}

def execute(b,p,q,spec,pins,guard,helper,extra):
    started=time.monotonic();run=Path('/private/tmp')/('carry-kswb-one-mutant-'+uuid.uuid4().hex);run.mkdir();project=run/'project'
    report={'phases':[],'classification':'inconclusive','resource_abort':False,'timed_out':False,'deadline_seconds':600,'adapter_sha256':digest(__file__),'case':spec,'input_tool_hashes':pins,'expected_suite_tests':p['expected_suite_tests']};code=2;expected=spec['expected_input_map'];snapshot=None
    guard.snapshot=helper.SampledDeadline(guard.snapshot,started);c=guard.CancellationGuard(report)
    with guard.GLOBAL_LOCK.open('a') as lock,c:
        try:
            c.install();helper.install_interrupt(c);fcntl.flock(lock.fileno(),fcntl.LOCK_EX|fcntl.LOCK_NB);b.validate_environment(os.environ);guard.snapshot(report,prelaunch=True)
            report['origins_before_sha256']=b.verify_plan(p,guard);report['baseline']=baseline(b,p,spec['baseline_receipt'],spec['baseline_sha256'],spec['baseline_acceptance'],spec['baseline_acceptance_sha256'],guard)
            report['library_objects_before_sha256']={k:v['sha256'] for k,v in b.library_support().items()}
            need(shutil.disk_usage(guard.DATA).free-sum(x['bytes'] for x in q['files'].values())>=guard.DISK_FLOOR+512*1024**2,'precopy headroom insufficient')
            project.mkdir()
            for i,(rel,item) in enumerate(q['files'].items()):
                c.check()
                if i%16==0:guard.snapshot(report,prelaunch=True)
                dst=project/rel;dst.parent.mkdir(parents=True,exist_ok=True)
                with Path(item['origin']).open('rb') as src,dst.open('xb') as out:shutil.copyfileobj(src,out)
            report['copied_before_sha256']=guard.inspect(project,expected,True);b.verify_plan(p,guard)
            env=dict(os.environ);native=dict(env,FOUNDRY_DYNAMIC_TEST_LINKING='false');configs={}
            for label,environ,options in [('config-default',env,[]),('config-native',native,[]),('config-diagnostic',native,['--extra-output','storageLayout'])]:
                need(b.zero_code(guard.execute([pins['forge']['path'],'config','--json',*options],project,environ,run,label,report,c)),'config phase failed');configs[label]=extra.load(run/(label+'.stdout'))
            report['config_deltas']=b.validate_configs(configs,pins,extra)
            command=b.build_native_command(pins,project);need(b.build_native_command(pins,Path('/$OWNED_RUN/project'))==spec['command'],'frozen command mismatch');report['command']=command
            guard.write_json(run/'launch.json',report);result=guard.execute(command,project,native,run,'forge-test',report,c);report['test_process_exit_code']=result
            report['log_counters']=guard.scan_log_paths([run/'forge-test.stdout',run/'forge-test.stderr'])
            need(report['log_counters']['log_parse_complete'] and not report['log_counters']['skip_lines'],'incomplete or skipped raw outcomes')
            parsed=parse_native(bounded(run/'forge-test.stdout',16*1024**2).decode(),p['expected_suite_tests'],b.ROOTS);report['selected_results']=parsed
            report['compiled_identity']=b.verify_outputs(project,q,configs['config-diagnostic'],coverage=False,outdir=run/'native-out')
            snapshot=b.snapshot_native_outputs(run);report['native_outputs_before_finalization']=snapshot
            report['classification']=classify(result,parsed,spec['allowed_failures'],spec['primary_detector']);code=0
            guard.snapshot(report,prelaunch=True);c.check()
        except guard.Cancelled as exc:c.defer();code=128+exc.signum;report.update(classification='inconclusive',error=str(exc))
        except BaseException as exc:
            code=124 if isinstance(exc,helper.SymbolicTimeout) else (86 if isinstance(exc,guard.ResourceAbort) else 2)
            report.update(classification='inconclusive',error=type(exc).__name__+': '+str(exc),timed_out=isinstance(exc,helper.SymbolicTimeout),resource_abort=isinstance(exc,guard.ResourceAbort))
        finally:
            try:
                report['origins_after_sha256']=b.verify_plan(p,guard);report['library_objects_after_sha256']={k:v['sha256'] for k,v in b.library_support().items()}
                if project.exists():report['copied_after_sha256']=guard.inspect(project,expected,True)
                if snapshot is not None:report['native_outputs_final']=b.verify_native_outputs(run,snapshot)
                elif (run/'native-out').is_dir() and (run/'native-cache').is_dir():report['partial_native_outputs']=b.snapshot_native_outputs(run)
                need(digest(__file__)==spec['adapter_sha256'] and digest(BASE)==BASE_SHA and digest(MANIFEST)==spec['mutation_manifest_sha256'] and digest(spec['variant_path'])==spec['variant_sha256'],'adapter or inputs changed')
                b.dependencies()
                report['baseline_reauthenticated_final']=baseline(b,p,spec['baseline_receipt'],spec['baseline_sha256'],spec['baseline_acceptance'],spec['baseline_acceptance_sha256'],guard)
            except BaseException as exc:report.update(classification='inconclusive',identity_error=str(exc));code=2
            groups=[]
            for phase in report['phases']:
                if phase.get('started'):
                    try:os.killpg(phase['process_group'],0)
                    except ProcessLookupError:continue
                    except OSError:pass
                    groups.append(phase['process_group'])
            report['owned_groups_confirmed_gone']=not groups;pending=c.pending if groups else c.seal()
            if groups or pending is not None:report.update(classification='inconclusive',unresolved_groups=groups);code=128+pending if pending is not None else 2
            report.update(exit_code=code,elapsed_seconds=time.monotonic()-started,terminal_cancellation_cutoff_sealed=c.sealed,cancellation_signal_count=c.received_count,cancellation_signals=list(c.received))
            guard.write_json(run/'result.json',report)
    print(json.dumps({'result':str(run/'result.json'),'exit_code':code}));return code

def main():
    ap=argparse.ArgumentParser(description=__doc__);ap.add_argument('--execute',action='store_true');ap.add_argument('--case',type=Path);ap.add_argument('--case-sha256');ap.add_argument('--adapter-sha256');args=ap.parse_args()
    need(sys.flags.isolated==1 and sys.flags.no_site==1 and sys.dont_write_bytecode,'use -I -S -B')
    need(args.case is not None,'parent case JSON required');spec=pinned_json(args.case,args.case_sha256)
    need(digest(__file__)==args.adapter_sha256==spec['adapter_sha256'],'adapter parent pin mismatch')
    need(spec['base_sha256']==BASE_SHA and spec['plan_sha256']==PLAN_SHA,'base/plan parent pins mismatch')
    b=load_base();b.validate_environment(os.environ)
    p=pinned_json(PLAN,PLAN_SHA);m=pinned_json(MANIFEST,spec['mutation_manifest_sha256'])
    matches=[v for v in m['variants'] if v['id']==spec['variant_id']];need(len(matches)==1,'one selected variant required');v=matches[0]
    need(spec['variant_path']==v['variant_path'] and spec['variant_sha256']==v['new_whole_file_sha256'],'variant parent pin mismatch');q,expected=mutation(p,m,v)
    need(expected==spec['expected_input_map'],'mutated expected map parent pin mismatch')
    pins,_=b.dependencies();need(spec['command']==b.build_native_command(pins,Path('/$OWNED_RUN/project')),'command parent pin mismatch')
    names={suite+'.'+name for suite,tests in p['expected_suite_tests'].items() for name in tests}
    need(type(spec['allowed_failures']) is dict and set(spec['allowed_failures'])<=names and spec['primary_detector'] in names,'unrecognized permitted failure identity')
    for pattern in spec['allowed_failures'].values():need(type(pattern) is str and len(pattern)<=4096,'failure reason pattern malformed');re.compile(pattern)
    guard=b.loadpin(Path(pins['guard']['path']),b.PIN_SHAS['guard'],'pilot_guard');b.verify_plan(p,guard)
    need(len(p['compiler_sources'])==54 and len(p['files'])==1250 and len(p['library_namespace']['objects'])==1231 and sum(map(len,p['expected_suite_tests'].values()))==38,'scope counts changed')
    if not args.execute:print(json.dumps({'status':'proposal-checked-no-execution','baseline_pin_present':bool(spec.get('baseline_receipt') and spec.get('baseline_sha256'))}));return 0
    need(spec.get('baseline_receipt') and re.fullmatch('[a-f0-9]{64}',spec.get('baseline_sha256') or '') and spec.get('baseline_acceptance') and re.fullmatch('[a-f0-9]{64}',spec.get('baseline_acceptance_sha256') or ''),'green matching ordinary38 baseline and explicit phase-only acceptance parent pins required')
    helper=b.loadpin(Path(pins['helper']['path']),b.PIN_SHAS['helper'],'pilot_deadline');extra=b.loadpin(Path(pins['extra_adapter']['path']),b.PIN_SHAS['extra_adapter'],'pilot_config')
    return execute(b,p,q,spec,pins,guard,helper,extra)
if __name__=='__main__':sys.exit(main())
