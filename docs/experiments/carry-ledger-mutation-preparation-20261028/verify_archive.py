#!/usr/bin/env python3
"""Portable troubleshooting/source-availability verification; never imports analysis tools."""
import argparse,hashlib,json,re,tarfile
from pathlib import Path

FILE_CAP=32*1024**2
TOTAL_CAP=256*1024**2
ARCHIVE_CAP=64*1024**2
EPOCHS={'0047657845c64a39b90ec00cb1b75b3b','546ad9bb8fa34890b188be5d676526e4','c1def4cfd26941028ed83620f17bdb3d','c745a1c6e3684e38b95e04e76f68cbd5','cfc0f6dc83a54583bab091a8e87cafd6'}

def sha(path):
    h=hashlib.sha256()
    with path.open('rb') as f:
        for b in iter(lambda:f.read(65536),b''):h.update(b)
    return h.hexdigest()

def exact(x):return json.dumps(x,sort_keys=True,separators=(',',':'),allow_nan=False)

def stream(archive,manifest,origins=False):
    if archive.stat().st_size>=ARCHIVE_CAP or archive.stat().st_size!=manifest['archive']['bytes'] or sha(archive)!=manifest['archive']['sha256']:raise ValueError('archive identity/cap')
    expected={x['member']:x for x in manifest['members']}
    if len(expected)!=len(manifest['members']):raise ValueError('duplicate manifest name')
    seen=set();total=0;saved={};texts={}
    captures={'prepared/GENERATOR_IMPLEMENTATION_MANIFEST.json','prepared/mutation/NATIVE66_PREPARATION.json','dependency/SOURCE_PACKET_DEPENDENCY.json','dependency/e040-EVIDENCE_MANIFEST.json','generation-baseline47/result.json','instrument/INPUT_MANIFEST.json'}
    with tarfile.open(archive,'r|gz') as tar:
        for m in tar:
            name=m.name;p=Path(name)
            if m.type!=tarfile.REGTYPE or name in seen or name not in expected or p.is_absolute() or '..' in p.parts or p.as_posix()!=name:raise ValueError('unsafe/unexpected/nonregular member')
            seen.add(name);x=expected[name];total+=m.size
            if m.size>FILE_CAP or total>TOTAL_CAP:raise ValueError('payload cap')
            if (m.mode,m.uid,m.gid,m.uname,m.gname,m.mtime)!=(420,0,0,'','',0) or m.size!=x['bytes'] or any(k!='path' for k in m.pax_headers):raise ValueError('noncanonical header')
            capture=name in captures or (name.startswith('generator-runs/') and name.endswith(('/result.json','/inventory.json'))) or name.startswith('fifth-raw-returned-maps/') or name.startswith('parent-postdiagnostic-reviews/') or (name.startswith('runs/native-candidate-') and name.endswith('/result.json')) or name=='generation-baseline47/forge-test.stdout' or name=='objects/49d785b0ec4081db10e018ccf6824dd8907dc0881e2b65c9cc135adf57cc0c13'
            h=hashlib.sha256();data=bytearray() if capture else None
            with tar.extractfile(m) as f:
                for b in iter(lambda:f.read(65536),b''):
                    h.update(b)
                    if capture:data.extend(b)
            if h.hexdigest()!=x['sha256']:raise ValueError('payload hash')
            if capture:
                if name.endswith('.stdout') or name.startswith('objects/'):texts[name]=data.decode()
                else:saved[name]=json.loads(data)
            if origins:
                src=Path(x['origin'])
                if not src.is_file() or any(q.is_symlink() for q in (src,*src.parents)) or src.stat().st_size!=x['bytes'] or sha(src)!=x['sha256']:raise ValueError('current origin differs')
    if seen!=set(expected) or total!=manifest['archive']['payload_bytes'] or len(seen)!=manifest['archive']['member_count']:raise ValueError('incomplete archive')
    return expected,saved,texts,total

def project_checks(expected,saved,texts,dependency_archive):
    implementation=saved['prepared/GENERATOR_IMPLEMENTATION_MANIFEST.json']
    if len(implementation['files'])!=591:raise ValueError('591 framework source/metadata files required')
    actual={n.removeprefix('installed-framework/') for n in expected if n.startswith('installed-framework/') and n!='installed-framework/pyvenv.cfg'}
    if actual!=set(implementation['files']):raise ValueError('framework membership differs')
    for rel,item in implementation['files'].items():
        entry=expected['installed-framework/'+rel]
        if entry['sha256']!=item['sha256'] or entry['bytes']!=item['bytes']:raise ValueError('framework source differs')
    if expected['installed-framework/pyvenv.cfg']['sha256']!=implementation['python']['venv_config']['sha256']:raise ValueError('venv metadata differs')
    if expected['derived-images/solc_select.py']['sha256']!='38657022ae38a0d587251f5922bc2c7ec4ec73e382b206fdd035750d814df247':raise ValueError('derived import image differs')
    frozen={'prepared/generate_inventory.py':'486c39ba6333581e7230dc8c0721e12a361a6ae38715df3f164b22c65a5747d9','prepared/run_generator_guarded.py':'852faf98c362df9d03ca74d738461f3278c7b8f2d2efa72b9b6784b85fce5745','prepared/rejected_patch_diagnostics.py':'6db443ad208a36af051d776641e7d18054c5d922afd7c454b7de6a50960e517d','prepared/solc_select_import_adapter.py':'4effc9accc1d0acef507d1d6bbb8aa6a6f89c1173f161560e1cb9a2f00e3fec2','prepared/generator_integrity.py':'8f8518efa286661c571c538a0008fef800163e245de6d44857ddee0b7e8abc3b'}
    for name,digest in frozen.items():
        if expected[name]['sha256']!=digest:raise ValueError('uncorrected source snapshot differs')
    results={n.split('/')[1]:v for n,v in saved.items() if n.startswith('generator-runs/') and n.endswith('/result.json')}
    inventories={n.split('/')[1]:v for n,v in saved.items() if n.startswith('generator-runs/') and n.endswith('/inventory.json')}
    if set(results)!=EPOCHS or set(inventories)!=EPOCHS:raise ValueError('five diagnostic epochs required')
    for epoch,result in results.items():
        if type(result.get('exit_code')) is not int or result['exit_code']!=2 or type(result.get('process_exit_code')) is not int or result['process_exit_code']!=2 or result.get('classification')!='INCONCLUSIVE':raise ValueError('failed epoch relabelled')
        inventory=inventories[epoch]
        if inventory.get('status')!='INCONCLUSIVE' or inventory.get('kill_rate') is not None:raise ValueError('unaccepted inventory/score scope differs')
        for phase in result['phases']:
            for suffix in ['stdout','stderr']:
                if expected['generator-runs/'+epoch+'/'+phase['label']+'.'+suffix]['sha256']!=phase[suffix+'_sha256']:raise ValueError('generation log pin differs')
    fifth=inventories['cfc0f6dc83a54583bab091a8e87cafd6']
    for raw in fifth['raw_returned_results']:
        name='fifth-raw-returned-maps/'+raw['operator']+'.json';entry=expected[name]
        if entry['sha256']!=raw['canonical_json_sha256'] or entry['bytes']!=raw['bytes'] or hashlib.sha256(raw['canonical_json'].encode()).hexdigest()!=entry['sha256']:raise ValueError('raw map serialization differs')
    ror=expected['fifth-raw-returned-maps/ROR.json']
    if ror['bytes']!=109590 or ror['sha256']!='0dc300c5b87eb53b7dfa3fcdc2215c930acb4ce5d158060b41ea34b7ea75752c':raise ValueError('raw ROR identity differs')
    if sum(len(v) for v in saved['fifth-raw-returned-maps/ROR.json']['patches'].values())!=590:raise ValueError('raw returned ROR count differs')
    aor_review=saved['parent-postdiagnostic-reviews/PARENT_AOR_RETURNED_PATCH_REVIEW.json']
    lor_review=saved['parent-postdiagnostic-reviews/PARENT_LOR_RETURNED_PATCH_REVIEW.json']
    if aor_review.get('status')!='PASS' or aor_review['raw_AOR_sha256']!=expected['fifth-raw-returned-maps/AOR.json']['sha256'] or exact([aor_review['patches'],aor_review['single_arithmetic_character_edits']])!='[464,464]' or exact(aor_review['AST_gap_matches'])!=exact({'BinaryOperation':400,'Assignment':64}):raise ValueError('parent AOR returned-byte review differs')
    if lor_review.get('status')!='CONFIRMED_INSTALLED_PRODUCER_DEFECT' or lor_review['raw_LOR_sha256']!=expected['fifth-raw-returned-maps/LOR.json']['sha256'] or exact([lor_review['returned_patches'],lor_review['confirmed_cropped_chained_conditions']])!='[22,4]':raise ValueError('parent LOR truncation review differs')
    baseline=saved['generation-baseline47/result.json']
    if expected['generation-baseline47/result.json']['sha256']!='6f772d7fe276a17b0734b154759ab9b32913f90c54280baf23273d7e201ebe4e' or type(baseline.get('exit_code')) is not int or baseline['exit_code']!=0 or baseline.get('test_process_exit_code')!=0:raise ValueError('native47 baseline differs')
    if len(baseline['before_sha256'])!=1242 or exact(baseline['before_sha256'])!=exact(baseline['after_sha256']):raise ValueError('old baseline maps differ')
    counters=baseline['log_counters']
    if exact([counters['pass_lines'],counters['fail_lines'],counters['skip_lines']])!='[47,0,0]' or counters['compilation_file_counts']!=[38]:raise ValueError('native47 observed proof differs')
    raw_passes=re.findall(r'^\[PASS\] (test\w+)\(',texts['generation-baseline47/forge-test.stdout'],re.M)
    if len(raw_passes)!=47 or len(set(raw_passes))!=47:raise ValueError('native47 raw outcomes differ')
    by_origin={x['origin']:x for x in expected.values()}
    for proof in baseline['build_info']:
        item=by_origin.get(proof['path'])
        if not item or item['sha256']!=proof['sha256'] or item['bytes']!=proof['bytes'] or proof['ast_source_count']!=38:raise ValueError('full38 compiler proof missing')
    artifact=by_origin.get(baseline['ledger_layout']['artifact'])
    if not artifact or artifact['sha256']!=baseline['ledger_layout']['artifact_sha256']:raise ValueError('old Ledger artifact missing')
    for phase in baseline['phases']:
        for suffix in ['stdout','stderr']:
            if expected['generation-baseline47/'+phase['label']+'.'+suffix]['sha256']!=phase[suffix+'_sha256']:raise ValueError('native47 log binding differs')
    dependency=saved['dependency/SOURCE_PACKET_DEPENDENCY.json'];dep_manifest=saved['dependency/e040-EVIDENCE_MANIFEST.json']
    if expected['dependency/e040-EVIDENCE_MANIFEST.json']['sha256']!=dependency['manifest_sha256'] or dep_manifest['archive']['sha256']!=dependency['archive_sha256']:raise ValueError('dependency manifest identity differs')
    dep_expected,dep_saved,dep_texts,_total=stream(dependency_archive,dep_manifest,False)
    if len([n for n in dep_expected if n.startswith('objects/')])!=749:raise ValueError('749 dependency objects missing')
    inputs=dep_saved['instrument/INPUT_MANIFEST.json']
    for files in inputs['variants'].values():
        if len(files)!=1246 or sum(n.startswith('lib/') for n in files)!=1231:raise ValueError('dependency maps incomplete')
        for value in files.values():
            entry=dep_expected.get('objects/'+value['sha256'])
            if entry is None or entry['bytes']!=value['bytes']:raise ValueError('dependency input object absent')
    candidate_source=dep_texts['objects/49d785b0ec4081db10e018ccf6824dd8907dc0881e2b65c9cc135adf57cc0c13'].encode()
    if candidate_source[7648:7664]!=b'ret.length != 32' or candidate_source[:7648].count(b'\n')+1!=188:raise ValueError('confirmed ROR source span differs')
    raw_ror=[p for rows in saved['fifth-raw-returned-maps/ROR.json']['patches'].values() for p in rows]
    rejected=[p for p in raw_ror if p['start']==7648 and p['end']==7664]
    if not rejected or len(rejected[0]['old_string'].encode())!=75 or len(rejected[0]['new_string'].encode())!=53:raise ValueError('confirmed rejected ROR shape differs')
    raw_lor=[p for rows in saved['fifth-raw-returned-maps/LOR.json']['patches'].values() for p in rows]
    if len(raw_lor)!=22 or expected['fifth-raw-returned-maps/LOR.json']['sha256']!='2c4247d618cf0dd97d8ccd01f96f5b21933349e36d5ba063e294dcd9962f74a4':raise ValueError('raw LOR map differs')
    for index,missing in [(0,'registry_'),(1,'abi.decode'),(4,'withdrawalBatchHash')]:
        patch=raw_lor[index]
        if candidate_source[patch['start']:patch['end']].decode()!=patch['old_string'] or missing not in patch['old_string'] or missing in patch['new_string']:raise ValueError('confirmed LOR truncation example differs')
    for digest in baseline['before_sha256'].values():
        if 'objects/'+digest not in dep_expected:raise ValueError('old47 source byte unavailable from published dependency')
    prep=saved['prepared/mutation/NATIVE66_PREPARATION.json']
    if prep['status']!='PREPARED ONLY; no mutation or generator inventory accepted':raise ValueError('executor preparation relabelled')
    for name,digest in prep['pins'].items():
        if expected['prepared/mutation/'+name]['sha256']!=digest:raise ValueError('prepared executor pin differs')
    candidate_member=dependency['native66_candidate_member']
    if dep_expected[candidate_member]['sha256']!=prep['execution_baseline']['sha256'] or prep['execution_baseline']['sha256']!=dependency['native66_candidate_sha256']:raise ValueError('native66 baseline unavailable')
    if dep_expected[dependency['native66_manifest_member']]['sha256']!=prep['manifest']['sha256'] or dep_expected[dependency['native66_runner_member']]['sha256']!=prep['gate']['sha256']:raise ValueError('native66 gate/manifest unavailable')
    candidate=dep_saved[candidate_member]
    for proof in candidate['build_info']:
        item=next((v for v in dep_expected.values() if v['origin']==proof['path']),None)
        if not item or item['sha256']!=proof['sha256'] or proof['ast_source_count']!=42:raise ValueError('native66 full42 output unavailable')
    return {'installed_files':591,'failed_epochs':5,'raw_ROR_serialization_patches':590,'accepted_inventory':False,'score':None,'executor':'PREPARED ONLY; no calibration','dependency_objects':749,'dependency_inputs_each':1246}

if __name__=='__main__':
    p=argparse.ArgumentParser(description=__doc__);p.add_argument('--root',type=Path,default=Path(__file__).resolve().parent);p.add_argument('--source-packet',type=Path);p.add_argument('--check-origins',action='store_true');a=p.parse_args();m=json.loads((a.root/'EVIDENCE_MANIFEST.json').read_bytes());e,s,t,total=stream(a.root/'evidence.tar.gz',m,a.check_origins)
    dependency=a.source_packet or a.root/m['dependency']['relative_directory']/'evidence.tar.gz';result=project_checks(e,s,t,dependency);result.update(members=len(e),payload_bytes=total,origins_checked=a.check_origins,scope='Troubleshooting bytes/status/source availability only; no generation/compiler/mutation execution or accepted denominator')
    print(json.dumps(result,indent=2))
