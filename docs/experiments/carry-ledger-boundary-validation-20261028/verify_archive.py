#!/usr/bin/env python3
"""Portable byte-exact packet/source/status verifier, without native execution."""
import argparse,hashlib,json,re,tarfile
from pathlib import Path

FILE_CAP=32*1024**2
TOTAL_CAP=256*1024**2
ARCHIVE_CAP=64*1024**2
EXCLUDED='test_Gas_ColdWorstBranchWithdrawalBatchFitsReserveSchedule'

def sha(path):
    h=hashlib.sha256()
    with path.open('rb') as f:
        for b in iter(lambda:f.read(65536),b''):h.update(b)
    return h.hexdigest()

def exact(value):return json.dumps(value,sort_keys=True,separators=(',',':'),allow_nan=False)

def verify(archive,manifest,origins=False,project_checks=True):
    if archive.stat().st_size>=ARCHIVE_CAP or archive.stat().st_size!=manifest['archive']['bytes'] or sha(archive)!=manifest['archive']['sha256']:raise ValueError('archive identity/cap')
    expected={x['member']:x for x in manifest['members']}
    if len(expected)!=len(manifest['members']):raise ValueError('duplicate manifest name')
    seen=set();total=0;saved={};text={}
    with tarfile.open(archive,'r|gz') as tar:
        for m in tar:
            name=m.name;p=Path(name)
            if m.type!=tarfile.REGTYPE or not m.isfile() or name in seen or name not in expected or p.is_absolute() or '..' in p.parts or p.as_posix()!=name:raise ValueError('unsafe/duplicate/unexpected member')
            x=expected[name];seen.add(name);total+=m.size
            if m.size>FILE_CAP or total>TOTAL_CAP:raise ValueError('payload cap')
            if (m.mode,m.uid,m.gid,m.uname,m.gname,m.mtime)!=(420,0,0,'','',0) or m.size!=x['bytes'] or any(k!='path' for k in m.pax_headers):raise ValueError('noncanonical header')
            capture=name in ['instrument/INPUT_MANIFEST.json','instrument/EXPECTED_NAMES.json'] or (name.startswith('runs/') and name.endswith(('/result.json','/parent-review.json','/ledger-coverage.json','/forge-test.stdout')))
            content=bytearray() if capture else None;h=hashlib.sha256()
            with tar.extractfile(m) as f:
                for b in iter(lambda:f.read(65536),b''):
                    h.update(b)
                    if capture:content.extend(b)
            if h.hexdigest()!=x['sha256']:raise ValueError('payload hash')
            if name.startswith('objects/') and p.name!=x['sha256']:raise ValueError('object filename hash')
            if capture:
                if name.endswith('.stdout'):text[name]=content.decode()
                else:saved[name]=json.loads(content)
            if origins:
                src=Path(x['origin'])
                if not src.is_file() or any(q.is_symlink() for q in (src,*src.parents)) or src.stat().st_size!=x['bytes'] or sha(src)!=x['sha256']:raise ValueError('current origin differs')
    if seen!=set(expected) or total!=manifest['archive']['payload_bytes'] or len(seen)!=manifest['archive']['member_count']:raise ValueError('incomplete payload set')
    if project_checks:
        inputs=saved['instrument/INPUT_MANIFEST.json'];names=saved['instrument/EXPECTED_NAMES.json'];all_names={n for suite in names.values() for n in suite}
        if len(all_names)!=66 or len(names)!=7:raise ValueError('expected successor names')
        objects=[n for n in seen if n.startswith('objects/')]
        if len(objects)!=749:raise ValueError('source object count')
        for variant,files in inputs['variants'].items():
            if len(files)!=1246 or sum(k.startswith('lib/') for k in files)!=1231:raise ValueError('full input inventory')
            for item in files.values():
                obj=expected.get('objects/'+item['sha256'])
                if obj is None or obj['bytes']!=item['bytes']:raise ValueError('source object missing')
        for pin_name,pin in inputs['pins'].items():
            if pin_name in ['forge','solc','ps','memory_pressure','sysctl']:continue
            if expected['pins/'+pin_name]['sha256']!=pin['sha256'] or expected['pins/'+pin_name]['bytes']!=pin['bytes']:raise ValueError('helper/input pin binding')
        successes=[];refusals=[]
        for name,d in saved.items():
            if not name.startswith('runs/') or not name.endswith('/result.json'):continue
            run=name.rsplit('/',1)[0]
            if d.get('manifest_sha256')!=expected['instrument/INPUT_MANIFEST.json']['sha256'] or d.get('runner_sha256')!=expected['instrument/run_successor_validation.py']['sha256']:raise ValueError('instrument identity differs')
            if type(d.get('exit_code')) is not int:raise ValueError('terminal exit type')
            if d['exit_code']==86:
                if d.get('resource_abort') is not True or d.get('test_execution_started') is not False or d.get('phases')!=[]:raise ValueError('refusal not precompiler')
                refusals.append(name);continue
            if d['exit_code']!=0 or type(d.get('test_process_exit_code')) is not int or d['test_process_exit_code']!=0:raise ValueError('successful run status')
            for flag in ['owned_groups_confirmed_gone','terminal_cancellation_cutoff_sealed','test_execution_started']:
                if d.get(flag) is not True:raise ValueError('terminal guard status')
            review=saved.get(run+'/parent-review.json')
            if not review or review.get('status')!='PASS' or review['receipt_sha256']!=expected[name]['sha256']:raise ValueError('parent native/coverage review missing')
            coverage=run.split('/')[1].startswith('coverage-');variant='candidate' if 'candidate-' in run else 'original';files=inputs['variants'][variant]
            source_map={rel:x['sha256'] for rel,x in files.items()}
            if exact(d['before_sha256'])!=exact(source_map) or exact(d['after_sha256'])!=exact(source_map):raise ValueError('terminal physical source maps differ')
            selected={n for suite in d['selected_results'].values() for n in suite};wanted=all_names-{EXCLUDED} if coverage else all_names
            if selected!=wanted or len(d['selected_results'])!=7:raise ValueError('selected names differ')
            raw=text[run+'/forge-test.stdout'];observed=re.findall(r'^\[PASS\] (test\w+)\(',raw,re.M)
            if len(observed)!=len(wanted) or set(observed)!=wanted or re.search(r'^\[(FAIL|SKIP)',raw,re.M):raise ValueError('raw named outcomes differ')
            counter=d['log_counters']
            if exact([counter['pass_lines'],counter['fail_lines'],counter['skip_lines']])!=exact([65 if coverage else 66,0,0]) or counter['log_parse_complete'] is not True:raise ValueError('bounded counters differ')
            if counter['compilation_file_counts']!=[43 if coverage else 42]:raise ValueError('compile-source count differs')
            for phase in d['phases']:
                if type(phase['exit_code']) is not int or phase['exit_code']!=0:raise ValueError('phase failure')
                for suffix in ['stdout','stderr']:
                    if expected[run+'/'+phase['label']+'.'+suffix]['sha256']!=phase[suffix+'_sha256']:raise ValueError('phase log binding differs')
            if coverage:
                summary=saved[run+'/ledger-coverage.json']
                if exact(summary['totals'])!=exact({'LF':439,'LH':428,'BRF':92,'BRH':82}) or summary['lcov_sha256']!=expected[run+'/lcov.info']['sha256']:raise ValueError('LCOV totals/hash differs')
                if review['native_baseline_sha256'] not in [x['sha256'] for n,x in expected.items() if n.startswith('runs/native-candidate-') and n.endswith('/result.json')]:raise ValueError('own native66 baseline differs')
            else:
                by_origin={x['origin']:x for x in expected.values()}
                for proof in d['build_info']:
                    entry=by_origin.get(proof['path'])
                    if not entry or entry['sha256']!=proof['sha256'] or entry['bytes']!=proof['bytes']:raise ValueError('full compiler proof binding differs')
                layout=d['ledger_layout'];entry=by_origin.get(layout['artifact'])
                if not entry or entry['sha256']!=layout['artifact_sha256']:raise ValueError('Ledger artifact binding differs')
                if not any(n.startswith(run+'/project/out/build-info/') for n in seen) or run+'/project/out/CuratorCarryLedger.sol/CuratorCarryLedger.json' not in seen:raise ValueError('selected compiler proof missing')
            successes.append(name)
        if len(successes)!=3 or len(refusals)!=1:raise ValueError('successful/refusal epoch inventory differs')
    return {'members':len(seen),'payload_bytes':total,'project_checks':project_checks,'origins_checked':origins,'scope':'Exact archived source/log/receipt/compiler-proof bindings; not AST coverage completeness or new execution'}

if __name__=='__main__':
    p=argparse.ArgumentParser(description=__doc__);p.add_argument('--root',type=Path,default=Path(__file__).resolve().parent);p.add_argument('--check-origins',action='store_true');a=p.parse_args()
    print(json.dumps(verify(a.root/'evidence.tar.gz',json.loads((a.root/'EVIDENCE_MANIFEST.json').read_bytes()),a.check_origins),indent=2))
