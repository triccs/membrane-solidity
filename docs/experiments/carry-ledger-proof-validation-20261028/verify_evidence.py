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

def compiler_from_gzip(raw,expected_sha,expected_bytes):
    require(type(expected_bytes) is int and 0<expected_bytes<=FILE_CAP,'uncompressed bound')
    with gzip.GzipFile(fileobj=io.BytesIO(raw)) as f:b=f.read(FILE_CAP+1)
    require(len(b)==expected_bytes and hashlib.sha256(b).hexdigest()==expected_sha,'lossless compiler gzip identity')
    return json.loads(b)
def artifact_binding(artifact,compiled):
    require(type(artifact.get('abi')) is list and type(compiled.get('abi')) is list and type(artifact.get('storageLayout')) is dict and type(compiled.get('storageLayout')) is dict,'required selected ABI/layout shapes')
    for field in ['abi','storageLayout']:require(exact(artifact[field])==exact(compiled[field]),'selected artifact/compiler '+field)
    require(type(artifact.get('rawMetadata')) is str and type(compiled.get('metadata')) is str and artifact['rawMetadata']==compiled['metadata'],'artifact actual string rawMetadata')
    for field in ['bytecode','deployedBytecode']:
        a=artifact[field];b=compiled['evm'][field]
        require(type(a['object']) is str and type(b['object']) is str and a['object'].removeprefix('0x')==b['object'].removeprefix('0x'),'artifact bytecode')
        for k in ['linkReferences','immutableReferences']:
            require((k in a)==(k in b),'artifact reference key presence')
            if k in a:require(exact(a[k])==exact(b[k]),'artifact references typed canonical value')
ROR='calibrations/ROR468-v2/'
LOR='calibrations/LOR1063-proof-hardened/'
STOPPED='stopped-calibrations/LOR1063-v2-resource/'
CASES={ROR:('c39455d8fba0bb17866b2dcdb7160f153810dbb9f4b6b24dbf45280c8e0cf5d1','a23b18835f6701dabe86fdb1ee868fc8bfce92980f47a387e97923757b941bde','v2-frozen/',False),LOR:('fdc49728a47d6f9e1634b8f391f76c205173465686712a576194713fabf7fd88','2ac59dae55e33d653acdcf5df63bf121ef1a9d029a96a74b6a6d6fce07d464d6','proof-hardening-final/',True)}
SOURCE='contracts/vaults/CuratorCarryLedger.sol'
def receipt_status(receipt,complete):
    require(type(receipt['exit_code']) is int and receipt['exit_code']==0 and receipt['classification']=='DETECTED','reviewed deterministic detection status')
    require(receipt['semantic_credit'] is True and type(receipt['semantic_credit_units']) is int and receipt['semantic_credit_units']==1,'one unique case credit')
    for key in ['resource_abort','timed_out']:require(receipt[key] is False,'resource/time status')
    for key in ['owned_groups_confirmed_gone','terminal_cancellation_cutoff_sealed','post_control_completed']:require(receipt[key] is True,'cleanup/after status')
    oracle=receipt['witness_oracle_decision'];require(oracle['complete_execution'] is complete and oracle['fuzz_credit_enabled'] is False and oracle['fuzz_failure_candidates']==[],'honest completeness/no fuzz credit')
    require(oracle['semantic_credit'] is True and type(oracle['semantic_credit_units']) is int and oracle['semantic_credit_units']==1 and oracle['verdict']=='DETECTED','nested case decision')
def selected_from_plan(plan):
    e={x['member']:x for x in plan['members']};require(len(e)==plan['selected_count'],'selection duplicate/count');d={};text={};total=0
    for n,x in e.items():
        p=Path(x['origin']);require(p.is_file() and not any(q.is_symlink() for q in (p,*p.parents)),'nonregular selected origin');total+=x['bytes']
        require(x['bytes']<=FILE_CAP and total<=TOTAL_CAP and p.stat().st_size==x['bytes'] and sha(p)==x['sha256'],'selection bound/origin identity')
        if x['bytes']<4*1024**2:
            if n.endswith('.json'):d[n]=json.loads(p.read_bytes())
            elif n.endswith(('.json.gz','.log','.stdout')):text[n]=p.read_bytes()
    require(total==plan['payload_bytes'],'selection payload total');return e,d,text,total
def validate(root,e,d,text,deps):
    require(len(e)==213,'frozen213 member count');source_manifest=None;dep_entries={}
    for label,dep in deps.items():
        dm=d['dependencies/'+label+'-EVIDENCE_MANIFEST.json'];entry=e['dependencies/'+label+'-EVIDENCE_MANIFEST.json'];require(entry['sha256']==dep['manifest_sha256'],'dependency manifest binding')
        archive=(root/dep['relative_archive']).resolve();require(sha(archive)==dep['archive_sha256'],'dependency archive pin');de,ds,dt,_=verify(archive,dm,False,False);dep_entries[label]=de
        if label=='sources':source_manifest=ds['instrument/INPUT_MANIFEST.json'];wanted={n for names in ds['instrument/EXPECTED_NAMES.json'].values() for n in names}
    expected={rel:item['sha256'] for rel,item in source_manifest['variants']['candidate'].items()};require(len(expected)==1246,'all1246 candidate inputs')
    keys=[]
    for prefix,(receipt_sha,review_sha,code,complete) in CASES.items():
        r=d[prefix+'result.json'];receipt_status(r,complete)
        require(e[prefix+'result.json']['sha256']==receipt_sha and e[prefix+'PARENT_RUNTIME_REVIEW.json']['sha256']==review_sha,'exact parent reviewed case')
        require(r['reviewed_executor_sha256']==e[code+'run_one_mutant.py']['sha256'] and r['reviewed_core_sha256']==e[code+'mutation_core.py']['sha256'],'distinct executed code epoch')
        require(exact(r['pristine_before_sha256'])==exact(expected)==exact(r['final_pristine_sha256']),'physical restoration1246')
        require(not r.get('identity_error') and not r.get('cleanup_unresolved_groups'),'no identity/group errors')
        require(r['credit_key']==r['witness_oracle_decision']['credit_key'],'one unique mutant credit key');keys.append(r['credit_key'])
        for phase in r['phases']:
            for suffix in ['stdout','stderr']:require(e[prefix+phase['label']+'.'+suffix]['sha256']==phase[suffix+'_sha256'],'raw phase log identity')
        for label in ['before','after']:
            raw=text[prefix+'control-'+label+'.stdout'].decode();names=re.findall(r'^\[PASS\] (test\w+)\(',raw,re.M)
            require(len(names)==66 and set(names)==wanted and not re.search(r'^\[(FAIL|SKIP)',raw,re.M),'pristine all66')
            require(len(re.findall(r'^\[PASS\] testFuzz_\w+.*?\(runs: 256,',raw,re.M))==3,'three fuzz256')
            phase=next(x for x in r['phases'] if x['label']=='control-'+label);cmd=phase['command'];require(type(phase['exit_code']) is int and phase['exit_code']==0 and cmd[cmd.index('--fuzz-seed')+1]=='0x5c3','control process/seed')
        raw=text[prefix+'mutant-test.stdout'].decode().split('\nFailing tests:',1)[0];passed=re.findall(r'^\[PASS\] (test\w+)\(',raw,re.M);failed=re.findall(r'^\[FAIL:[^\n]*\] (\w+)\(',raw,re.M)
        if complete:require(len(passed)==65 and len(failed)==1 and set(passed+failed)==wanted and 'setUp' not in failed,'all66 mutant bodies65pass1fail')
        else:require(not passed and failed.count('setUp')==6 and len([n for n in failed if n.startswith('test_')])==4,'incomplete4body6setup62notrun')
        for witness in r['witness_oracle_decision']['semantic_evidence']:require(witness['name'] in failed and witness['raw'] in raw and witness['name'] in wanted and not witness['name'].startswith('test_Gas_'),'deterministic nongas body raw binding')
        require(bool(r['witness_oracle_decision']['semantic_evidence']),'actual deterministic evidence present')
        proof=d[prefix+'mutant-compiler-proof.json'];after=d[prefix+'control-after-compiler-proof.json']
        require(exact(proof)==exact(r['mutant_compiler_proof']) and exact(after)==exact(r['control_after']['compiler_proof']),'standalone/nested compiler proofs exact')
        artifact_entry=e[prefix+'mutant-Ledger.json'];retain=proof['retained_artifact'];require(artifact_entry['sha256']==proof['ledger_artifact_sha256']==retain['sha256'] and artifact_entry['bytes']==retain['bytes'],'selected artifact identity')
        storage=r['retained_mutant_build_info'];gz=next(n for n in e if n.startswith(prefix+'mutant-compiler-snapshot/') and n.endswith('.json.gz'));require(e[gz]['sha256']==storage['sha256'],'gzip storage pin')
        doc=compiler_from_gzip(text[gz],storage['uncompressed_sha256'],storage['uncompressed_bytes']);inputs=doc['input']['sources'];require(len(inputs)==42 and set(inputs)==set(doc['output']['sources']),'actual42 compiler graph')
        hashes={rel:hashlib.sha256(x['content'].encode()).hexdigest() for rel,x in inputs.items()};require(exact(hashes)==exact(proof['source_sha256']) and all(h==r['mutated_inputs_sha256'][rel] for rel,h in hashes.items()),'actual mutant compiler sources')
        require(all(isinstance(x.get('ast'),dict) for x in doc['output']['sources'].values()) and exact(doc['input']['settings'])==exact(proof['settings']),'full AST/settings')
        artifact_binding(d[prefix+'mutant-Ledger.json'],doc['output']['contracts'][SOURCE]['CuratorCarryLedger'])
        require(len(r['artifact_pruning'])==2 and all(x['candidate_count']==50 and len(x['removed'])==50 for x in r['artifact_pruning'].values()),'both50 authenticated pruning receipts')
        for kind,hashkey in [('full_pristine_after_build_info','build_info_sha256'),('pristine_after_Ledger','ledger_artifact_sha256')]:require(any(x['sha256']==after[hashkey] for x in dep_entries['calibration'].values()),'exact published pristine-after byte binding')
    require(len(set(keys))==2,'two distinct case credit keys, no campaign score')
    require(e[STOPPED+'result.json']['sha256']=='8493a652cbe17b3cc1f6984ddf3374eebfe4b17d4784efee246b820795eecfdf','exact stopped8493 receipt')
    stopped=d[STOPPED+'result.json'];require(type(stopped['exit_code']) is int and stopped['exit_code']==2 and stopped['classification']=='INCONCLUSIVE' and stopped['semantic_credit'] is False and stopped['resource_abort'] is True and 'control_after' not in stopped,'old8493 never relabelled')
    shared=d['bindings/STOPPED_LOR_SHARED_COMPILER_STORAGE.json'];require(e[shared['gzip_member']]['sha256']==shared['gzip_sha256'] and e[shared['preservation_member']]['sha256']==shared['preservation_sha256'],'stopped preserved bytes/sharedgzip identity')
    require(shared['uncompressed_sha256']=='b66b433f09cd4dfc3de3634ec90ee23158c32e279690c824334ff33bbce3dbf9' and shared['uncompressed_bytes']==26159040,'exact shared b66 bytes')
    require(e['negative-history/test_compiler_evidence_controls_initial_fixture.py']['sha256']=='1f1791f8aa61da2b74c0325e3cae3dd1a5138c51f65826e4e1990d2f9fda2fe6','old wrongfixture source preserved separately')
    oldred=d['parent-controls/compiler-proof-old-83f32ad05bb94d7e89521c4e882586c6/result.json'];require(oldred['test_methods_run']==39 and oldred['assertion_failures']==45 and oldred['errors']==13,'final oldRED scope')
    wrong=d['parent-controls/compiler-proof-old-953b2f3b9036455b879505bae7229850/result.json'];require(wrong['assertion_failures']==44 and wrong['errors']==14,'prior incidental wrongfixture history')
    require(e['proof-hardening-final/test_compiler_evidence_controls.py']['sha256']=='73d29a09cdd806a13a4a69d67464ebf6ed64623639c8fc264a7bfd059fcb3414','same final39 test source')
    compatibility=d['parent-controls/compiler-proof-real-f3bea52e66fc4f7d945ba441bc82cdce/result.json']
    require(e['parent-controls/compiler-proof-real-f3bea52e66fc4f7d945ba441bc82cdce/result.json']['sha256']=='7d0a87d791860946b9b43466799a39af873a5bbb254223adffbba9d8e30d1d5e' and compatibility['source_count']==42 and compatibility['compiler_sha256']==shared['uncompressed_sha256'],'exact real42/51 compatibility review binding, not rerun')
    require(e['parent-review/FOUR_MALFORMED_PROOF_REVIEW.json']['sha256']=='17d048ccf61922687c7ff6aac020bcef575d7c27044173cb12d8b3a3570bd1e7','four malformed-proof parent review')
    require(e['parent-controls/compiler-proof-old-83f32ad05bb94d7e89521c4e882586c6/result.json']['sha256']=='4297c3cce85dc09695c20b837cbd14078713ce15e20c6e18b28be5274b2d547c','exact final oldRED review')
    require(e['parent-controls/compiler-proof-new-4bf4c1b4737f4554950d85e7adaccd7b/result.json']['sha256']=='46d6426d9d47355de4be25ccd37bfdb9f9d3b393095c3b72bebf79246c575208','exact new167 review')
    new=d['parent-controls/compiler-proof-new-4bf4c1b4737f4554950d85e7adaccd7b/result.json'];require(type(new['exit_code']) is int and new['exit_code']==0,'new167 control process')
    for name,h in new['source_sha256'].items():require(e['proof-hardening-final/'+name]['sha256']==h,'parent167 tested source binding')
    require('Ran 167 tests' in text['parent-controls/compiler-proof-new-4bf4c1b4737f4554950d85e7adaccd7b/raw.log'].decode(),'new167 raw count')
    for n,c in d.items():
        if n.startswith('parent-controls/') and n.endswith('/result.json'):
            logkey='raw_log_sha256' if 'raw_log_sha256' in c else 'log_sha256' if 'log_sha256' in c else None
            if logkey:require(e[n.rsplit('/',1)[0]+'/raw.log']['sha256']==c[logkey],'parent raw log hash')
    return {'status':'PASS portable bindings only','members':len(e),'dependencies':4,'accepted_calibration_cases':2,'old_resource_refusal_unchanged':True,'scope':'Distinct native epochs and pure controls; no campaign score/adoption/fuzz replay acceptance'}
if __name__=='__main__':
    p=argparse.ArgumentParser();p.add_argument('--root',type=Path,default=Path(__file__).resolve().parent);p.add_argument('--selection',type=Path);p.add_argument('--check-origins',action='store_true');a=p.parse_args()
    if a.selection:
        plan=json.loads(a.selection.read_bytes());e,d,t,_=selected_from_plan(plan);deps=plan['dependencies']
    else:
        manifest=json.loads((a.root/'EVIDENCE_MANIFEST.json').read_bytes());e,d,t,_=verify(a.root/'evidence.tar.gz',manifest,a.check_origins,False);deps=manifest['dependencies']
    print(json.dumps(validate(a.root,e,d,t,deps),indent=2))
