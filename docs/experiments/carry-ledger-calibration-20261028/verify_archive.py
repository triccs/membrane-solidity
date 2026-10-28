#!/usr/bin/env python3
"""Portable byte-exact packet/source/status verifier, without native execution."""
import argparse,hashlib,json,re,tarfile
from pathlib import Path

FILE_CAP=32*1024**2
TOTAL_CAP=128*1024**2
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
            capture=(m.size<4*1024**2 and (name.endswith('.json') or name.endswith('.stdout') or name.endswith('49d785b0ec4081db10e018ccf6824dd8907dc0881e2b65c9cc135adf57cc0c13')))
            content=bytearray() if capture else None;h=hashlib.sha256()
            with tar.extractfile(m) as f:
                for b in iter(lambda:f.read(65536),b''):
                    h.update(b)
                    if capture:content.extend(b)
            if h.hexdigest()!=x['sha256']:raise ValueError('payload hash')
            if name.startswith('objects/') and p.name!=x['sha256']:raise ValueError('object filename hash')
            if capture:
                if not name.endswith('.json'):text[name]=bytes(content)
                else:saved[name]=json.loads(content)
            if origins:
                src=Path(x['origin'])
                if not src.is_file() or any(q.is_symlink() for q in (src,*src.parents)) or src.stat().st_size!=x['bytes'] or sha(src)!=x['sha256']:raise ValueError('current origin differs')
    if seen!=set(expected) or total!=manifest['archive']['payload_bytes'] or len(seen)!=manifest['archive']['member_count']:raise ValueError('incomplete payload set')
    return expected,saved,text,total

def require(condition,message):
    if not condition:raise ValueError(message)

def project(root,origins=False):
    manifest=json.loads((root/'EVIDENCE_MANIFEST.json').read_bytes());e,d,text,total=verify(root/'evidence.tar.gz',manifest,origins,False)
    for label,dep in manifest['dependencies'].items():
        dm=d['dependencies/'+label+'-EVIDENCE_MANIFEST.json'];archive=(root/dep['relative_archive']).resolve()
        require(sha(archive)==dep['archive_sha256'],'dependency archive pin')
        require(hashlib.sha256(json.dumps(dm,indent=2).encode()+b'\n').hexdigest()==dep['manifest_sha256'],'copied dependency manifest pin')
        verify(archive,dm,False,False)
    run='single-calibration/';receipt=d[run+'result.json'];review=d[run+'PARENT_CALIBRATION_REVIEW.json']
    require(e[run+'result.json']['sha256']=='e52fb96ab00169c98b6d7fd5de59fcee3b44aba1c3f7e8f4a040465b7eaf3d55','reviewed receipt')
    require(e[run+'PARENT_CALIBRATION_REVIEW.json']['sha256']=='49c086b50b84178e7051484a1be3f5df8942d19358f3a49dad8520268627f602','parent review')
    require(type(receipt['exit_code']) is int and receipt['exit_code']==0 and receipt['classification']=='SEMANTIC_DETECTION' and receipt['semantic_credit'] is True,'single calibration terminal status')
    for k in ['owned_groups_confirmed_gone','terminal_cancellation_cutoff_sealed']:require(receipt[k] is True,'cleanup/seal')
    for k in ['timed_out','resource_abort']:require(receipt[k] is False,'resources')
    require(receipt['reviewed_executor_sha256']==e['executor/run_one_mutant.py']['sha256'] and receipt['reviewed_core_sha256']==e['executor/mutation_core.py']['sha256'],'executor/core pins')
    require(exact(receipt['compile_target_manifest'])==exact(d['executor/NATIVE66_COMPILE_TARGET_MANIFEST.json']['targets']) and receipt['compile_target_manifest_sha256']==hashlib.sha256(exact(receipt['compile_target_manifest']).encode()).hexdigest(),'compile target pin')
    require(receipt['pristine_before_sha256']==receipt['pristine_restored_sha256']==receipt['final_pristine_sha256'] and len(receipt['final_pristine_sha256'])==1246,'physical pristine source restoration')
    for phase in receipt['phases']:
        for suffix in ['stdout','stderr']:require(e[run+phase['label']+'.'+suffix]['sha256']==phase[suffix+'_sha256'],'phase log pin')
    def outcomes(values,label,wanted):
        statuses=[x['status'] for suite in values.values() for x in suite.values()]
        require({k:statuses.count(k) for k in ['pass','fail','skip']}==wanted,'named outcome counts')
        raw=text[run+label+'.stdout'].decode();observed=re.findall(r'^\[(PASS|FAIL[^]]*|SKIP)\] (test\w+)\(',raw,re.M)
        require(len({name for status,name in observed})==66,'raw unique outcome count')
        for suite in values.values():
            for name,x in suite.items():require(x['raw'] in raw and name in x['raw'],'named raw binding')
    for label in ['before','after']:
        c=receipt['control_'+label];require(type(c['exit_code']) is int and c['exit_code']==0 and c['named_tests']==66,'pristine control')
        outcomes(c['outcomes'],'control-'+label,{'pass':66,'fail':0,'skip':0})
    outcomes(receipt['mutant_named_outcomes'],'mutant-test',{'pass':60,'fail':6,'skip':0})
    require(type(receipt['compile_exit_code']) is int and receipt['compile_exit_code']==0 and receipt['mutant_compiler_proof']['source_count']==42,'mutant compile graph')
    require(review['nongas_failures']==6 and review['gas_failures']==0,'nongas scope')
    require(receipt['mutant_compiler_proof']==d[run+'mutant-compiler-proof.json'],'compact compiler proof binding')
    return {'status':'PASS','members':len(e),'dependencies_verified':3,'calibrated_cases':1,'scope':'66 pristine before/after;60 pass6 fail mutant. No campaign score; full mutant build-info unavailable.'}

if __name__=='__main__':
    p=argparse.ArgumentParser(description=__doc__);p.add_argument('--root',type=Path,default=Path(__file__).resolve().parent);p.add_argument('--check-origins',action='store_true');a=p.parse_args();print(json.dumps(project(a.root,a.check_origins),indent=2))
