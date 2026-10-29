#!/usr/bin/env python3
"""Portable byte-exact packet/source/status verifier, without native execution."""
import argparse,hashlib,json,re,tarfile,gzip,io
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
            capture=(m.size<4*1024**2 and (name.endswith('.json') or name.endswith('.json.gz') or name.endswith('.log') or name.endswith('.stdout') or name.endswith('49d785b0ec4081db10e018ccf6824dd8907dc0881e2b65c9cc135adf57cc0c13')))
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

OLD='runs/mutant-468-2c12b661225341da9b6f16f26007705c/'
RESOURCE='runs/mutant-468-55a6d58065954f2f91d18bf6142aef32/'
CLEAN='runs/mutant-468-f0a4a67149114edd8f724712326e0972/'
SOURCE='contracts/vaults/CuratorCarryLedger.sol'
def status(d,resource):
    require(type(d['exit_code']) is int and d['exit_code']==2 and d['classification']=='INCONCLUSIVE' and d['semantic_credit'] is False,'strict refusal status must remain2/no credit')
    require(d['resource_abort'] is resource and d['timed_out'] is False,'resource/timeout status')
    for k in ['owned_groups_confirmed_gone','terminal_cancellation_cutoff_sealed']:require(d[k] is True,'cleanup/seal')
def compiler_from_gzip(raw,expected_sha,expected_bytes):
    require(type(expected_bytes) is int and 0<expected_bytes<=FILE_CAP,'uncompressed bound')
    with gzip.GzipFile(fileobj=io.BytesIO(raw)) as f:b=f.read(FILE_CAP+1)
    require(len(b)==expected_bytes and hashlib.sha256(b).hexdigest()==expected_sha,'lossless compiler gzip identity')
    return json.loads(b)
def artifact_binding(artifact,compiled):
    for field in ['abi','storageLayout']:require(exact(artifact[field])==exact(compiled[field]),'selected artifact/compiler '+field)
    require(artifact['rawMetadata']==compiled['metadata'],'artifact rawMetadata')
    for field in ['bytecode','deployedBytecode']:
        a=artifact[field];b=compiled['evm'][field]
        require(type(a['object']) is str and type(b['object']) is str and a['object'].removeprefix('0x')==b['object'].removeprefix('0x'),'artifact bytecode')
        for k in ['linkReferences','immutableReferences']:
            require((k in a)==(k in b),'artifact reference key presence')
            if k in a:require(exact(a[k])==exact(b[k]),'artifact references typed canonical value')
def project(root,origins=False):
    manifest=json.loads((root/'EVIDENCE_MANIFEST.json').read_bytes());e,d,text,total=verify(root/'evidence.tar.gz',manifest,origins,False)
    require(len(e)==186,'frozen186 members');source_manifest=None;dep_entries={}
    for label,dep in manifest['dependencies'].items():
        archive=(root/dep['relative_archive']).resolve();dm=d['dependencies/'+label+'-EVIDENCE_MANIFEST.json']
        require(sha(archive)==dep['archive_sha256'],'dependency archive identity')
        require(hashlib.sha256((json.dumps(dm,indent=2)+'\n').encode()).hexdigest()==dep['manifest_sha256'],'dependency manifest identity')
        de,ds,dt,_=verify(archive,dm,False,False);dep_entries[label]=de
        if label=='sources':
            source_manifest=ds['instrument/INPUT_MANIFEST.json'];wanted_names={name for values in ds['instrument/EXPECTED_NAMES.json'].values() for name in values}
    expected={rel:item['sha256'] for rel,item in source_manifest['variants']['candidate'].items()};require(len(expected)==1246,'source1246 dependency')
    for prefix,resource in [(OLD,False),(RESOURCE,True),(CLEAN,False)]:
        receipt=d[prefix+'result.json'];status(receipt,resource)
        require(exact(receipt['pristine_before_sha256'])==exact(expected)==exact(receipt['final_pristine_sha256']),'restored physical1246 sources')
        require(receipt['reviewed_executor_sha256'] in {x['sha256'] for n,x in e.items() if n.endswith('/run_one_mutant.py')},'executed source beforeimage identity')
        for phase in receipt['phases']:
            for suffix in ['stdout','stderr']:require(e[prefix+phase['label']+'.'+suffix]['sha256']==phase[suffix+'_sha256'],'phase log binding')
        baseline_raw=text[prefix+'control-before.stdout'].decode();baseline_names=re.findall(r'^\[PASS\] (test\w+)\(',baseline_raw,re.M)
        require(len(baseline_names)==66 and set(baseline_names)==wanted_names and not re.search(r'^\[(FAIL|SKIP)',baseline_raw,re.M),'all epochs pristine-before66')
        raw=text[prefix+'mutant-test.stdout'].decode().split('\nFailing tests:',1)[0]
        names=re.findall(r'^\[FAIL:[^\n]*\] (\w+)\(',raw,re.M)
        require(names.count('setUp')==6 and len([x for x in names if x.startswith('test_')])==4,'actual4body+6setup/62notrun shape')
        require('UnauthorizedFactory() != InvalidDecimals(78)' in raw,'decimals78 wrongerror precision')
        require('control-after' in [x['label'] for x in receipt['phases']] if prefix==CLEAN else 'control-after' not in [x['label'] for x in receipt['phases']],'post-control epoch distinction')
    clean=d[CLEAN+'result.json'];require(e[CLEAN+'result.json']['sha256']=='0e7cb8708712e539b59713bb21432d1ddf8b4484c3b3770e70f0c583a27adcd8','parent reviewed runtime')
    require(e[CLEAN+'PARENT_RUNTIME_REVIEW.json']['sha256']=='f50f082da2b3fcc400dcd989f6782424f670cd778a86aaba6dbf61e053245f46','parent runtime review')
    require(clean['post_control_attempted'] is True and clean['post_control_completed'] is True,'positive after-control completed')
    require(clean['reviewed_executor_sha256']==e['strict4569-frozen/run_one_mutant.py']['sha256'],'frozen4569 executable')
    for label in ['before','after']:
        raw=text[CLEAN+'control-'+label+'.stdout'].decode();passes=re.findall(r'^\[PASS\] (test\w+)\(',raw,re.M)
        require(len(passes)==66 and set(passes)==wanted_names and not re.search(r'^\[(FAIL|SKIP)',raw,re.M),'pristine66 raw control')
        fuzz=re.findall(r'^\[PASS\] (testFuzz_\w+).*?\(runs: 256,',raw,re.M);require(len(fuzz)==3,'three256run fuzz functions')
        phase=next(x for x in clean['phases'] if x['label']=='control-'+label);require(type(phase['exit_code']) is int and phase['exit_code']==0,'positive control process')
        cmd=phase['command'];require(cmd[cmd.index('--fuzz-seed')+1]=='0x5c3' and cmd[cmd.index('--fuzz-runs')+1]=='256','same frozen seed/runs')
    oldstore=d[OLD+'mutant-compiler-snapshot/COMPRESSED_STORAGE.json'];newstore=clean['retained_mutant_build_info']
    olddoc=compiler_from_gzip(text[OLD+'mutant-compiler-snapshot/8f958681fb27665e.json.gz'],oldstore['uncompressed_sha256'],oldstore['uncompressed_bytes'])
    shared=d[RESOURCE+'COMPILER_OUTPUT_SHARED_STORAGE.json']
    require(shared['gzip_sha256']==e[OLD+'mutant-compiler-snapshot/8f958681fb27665e.json.gz']['sha256']==oldstore['gzip_sha256'] and shared['uncompressed_sha256']==oldstore['uncompressed_sha256'] and shared['uncompressed_bytes']==oldstore['uncompressed_bytes'],'c1b shared exact compiler storage')
    newdoc=compiler_from_gzip(text[CLEAN+'mutant-compiler-snapshot/8f958681fb27665e.json.gz'],newstore['uncompressed_sha256'],newstore['uncompressed_bytes'])
    require(oldstore['uncompressed_sha256']==newstore['uncompressed_sha256'],'same actual compiler bytes across gzip containers')
    require(exact(d[CLEAN+'mutant-compiler-proof.json'])==exact(clean['mutant_compiler_proof']),'standalone mutant compiler proof/nested receipt equality')
    require(exact(d[CLEAN+'control-after-compiler-proof.json'])==exact(clean['control_after']['compiler_proof']),'standalone after compiler proof/nested receipt equality')
    proof_binding=d[CLEAN+'mutant-compiler-proof.json'];artifact_entry=e[CLEAN+'mutant-Ledger.json'];retained=proof_binding['retained_artifact']
    require(artifact_entry['sha256']==proof_binding['ledger_artifact_sha256']==retained['sha256'] and type(retained['bytes']) is int and artifact_entry['bytes']==retained['bytes'] and artifact_entry['origin']==retained['path'],'selected mutant Ledger exact proof/retention binding')
    require(not clean.get('identity_error') and not clean.get('cleanup_unresolved_groups'),'no identity/group errors')
    require(newstore['sha256']==e[CLEAN+'mutant-compiler-snapshot/8f958681fb27665e.json.gz']['sha256'],'new gzip retention identity')
    proof=d[CLEAN+'mutant-compiler-proof.json'];inputs=newdoc['input']['sources'];require(len(inputs)==42 and set(inputs)==set(newdoc['output']['sources']),'actual42 input/output graph')
    require(all(isinstance(x.get('ast'),dict) for x in newdoc['output']['sources'].values()),'full compiler AST presence')
    actual={rel:hashlib.sha256(item['content'].encode()).hexdigest() for rel,item in inputs.items()}
    require(exact(actual)==exact(proof['source_sha256']),'full compiler input source hash proof')
    require(all(actual[rel]==clean['mutated_inputs_sha256'][rel] for rel in actual),'compiler sources match authenticated actual mutant inputs')
    require(exact(newdoc['input']['settings'])==exact(proof['settings']),'full compiler settings proof')
    compiled=newdoc['output']['contracts'][SOURCE]['CuratorCarryLedger'];artifact_binding(d[CLEAN+'mutant-Ledger.json'],compiled)
    require(hashlib.sha256(exact(compiled).encode()).hexdigest()==proof['artifact_to_compiler']['compiled_contract_sha256'],'compiled contract hash')
    bindings=d['bindings/PRISTINE_AFTER_DEPENDENCY_BINDING.json']['bindings']
    for binding in bindings:
        x=dep_entries[binding['dependency']][binding['member']];require(x['sha256']==binding['sha256'] and x['bytes']==binding['bytes'],'pristine-after exact archived binding')
        after=d[CLEAN+'control-after-compiler-proof.json'];require(binding['sha256']==after['build_info_sha256' if binding['kind']=='build_info' else 'ledger_artifact_sha256'],'after compact proof to dependency binding')
    for phase,prune in clean['artifact_pruning'].items():
        require(prune['candidate_count']==50 and len(prune['removed'])==50,'authenticated50 artifact prune')
        require(all(not x['relative_path'].endswith('/CuratorCarryLedger.json') and '/build-info/' not in x['relative_path'] for x in prune['removed']),'selected proof protected')
    require(len(clean['artifact_pruning'])==2,'both authenticated prunes')
    for n,c in d.items():
        if n.startswith('parent-controls/') and n.endswith('/result.json'):
            require(type(c['exit_code']) is int and c['exit_code']==0,'parent controls process')
            log=n.rsplit('/',1)[0]+'/raw.log';require(e[log]['sha256']==c['raw_log_sha256'],'parent controls raw log')
            for name,h in c['source_sha256'].items():require(any(x['sha256']==h and Path(member).name==name for member,x in e.items()),'parent historical controls source binding')
    controls=d['parent-controls/authenticated-pruning-6d4017fbd11c4d6bbfb7848b1924f868/result.json']
    for name,h in controls['source_sha256'].items():require(e['strict4569-frozen/'+name]['sha256']==h,'parent95 source binding')
    require('Ran 95 tests' in text['parent-controls/authenticated-pruning-6d4017fbd11c4d6bbfb7848b1924f868/raw.log'].decode(),'parent95 raw count')
    return {'status':'PASS','members':len(e),'direct_dependencies_verified':3,'strict_inconclusive_epochs':3,'semantic_credit':False,'positive_after_control_tests':66,'scope':'Refusal cleanup validated; no score/new oracle/adoption'}
if __name__=='__main__':
    p=argparse.ArgumentParser();p.add_argument('--root',type=Path,default=Path(__file__).resolve().parent);p.add_argument('--check-origins',action='store_true');a=p.parse_args();print(json.dumps(project(a.root,a.check_origins),indent=2))
