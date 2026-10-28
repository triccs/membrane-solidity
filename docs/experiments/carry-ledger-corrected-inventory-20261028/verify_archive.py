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
            capture=(m.size<4*1024**2 and (name.endswith('.json') or name.endswith('49d785b0ec4081db10e018ccf6824dd8907dc0881e2b65c9cc135adf57cc0c13')))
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
    manifest=json.loads((root/'EVIDENCE_MANIFEST.json').read_bytes())
    expected,saved,text,total=verify(root/'evidence.tar.gz',manifest,origins,False)
    source=None
    for label,dep in manifest['dependencies'].items():
        dm=saved['dependencies/'+label+'-EVIDENCE_MANIFEST.json']
        require(hashlib.sha256((root.parent/Path(dep['relative_archive']).parent.name/'EVIDENCE_MANIFEST.json').read_bytes()).hexdigest()==dep['manifest_sha256'],'dependency manifest identity')
        archive=(root/dep['relative_archive']).resolve()
        require(sha(archive)==dep['archive_sha256'],'dependency archive identity')
        de,ds,dt,_=verify(archive,dm,False,False)
        if label=='sources':
            source=dt['objects/49d785b0ec4081db10e018ccf6824dd8907dc0881e2b65c9cc135adf57cc0c13']
            inputs=ds['instrument/INPUT_MANIFEST.json']
            require(len([n for n in de if n.startswith('objects/')])==749,'749 source objects')
            for files in inputs['variants'].values():
                require(len(files)==1246,'1246 source inputs')
                require(all('objects/'+v['sha256'] in de for v in files.values()),'source object resolution')
    inv=saved['generation/inventory.json'];receipt=saved['generation/result.json'];review=saved['generation/PARENT_INVENTORY_REVIEW.json']
    require(type(receipt['exit_code']) is int and receipt['exit_code']==0 and type(receipt['process_exit_code']) is int and receipt['process_exit_code']==0,'generation exit')
    for flag in ['owned_groups_confirmed_gone','terminal_cancellation_cutoff_sealed']:require(receipt[flag] is True,'generation cleanup/seal')
    for flag in ['timed_out','resource_abort']:require(receipt[flag] is False,'generation resource status')
    require(receipt['inventory_sha256']==expected['generation/inventory.json']['sha256'],'inventory receipt binding')
    require(review['status']=='APPROVED_FOR_CALIBRATION_ONLY','parent scope')
    records=inv['records'];require(len(records)==1083,'record count');keys=set();counts={op:0 for op in ['AOR','ROR','LOR']}
    for r in records:
        a,b=r['start'],r['end'];require(type(a) is int and type(b) is int and 0<=a<b<=len(source),'record offsets')
        old,new=bytes.fromhex(r['old_hex']),bytes.fromhex(r['new_hex'])
        require(source[a:b]==old and hashlib.sha256(source).hexdigest()==r['base_sha256'],'exact source preimage')
        require(hashlib.sha256(source[:a]+new+source[b:]).hexdigest()==r['mutated_sha256'],'mutated source hash')
        key=(r['operator'],a,b,old,new);require(key not in keys,'duplicate record');keys.add(key);counts[r['operator']]+=1
    require(counts=={'AOR':464,'ROR':590,'LOR':29},'operator counts')
    rawkeys=set()
    for raw in inv['raw_returned_results']:
        require(raw['status']=='COMPLETE','raw serialization status')
        patches=json.loads(raw['canonical_json'])['patches']
        for values in patches.values():
            for p in values:rawkeys.add((raw['operator'],p['start'],p['end'],p['old_string'].encode(),p['new_string'].encode()))
    require(rawkeys==keys,'all three raw maps exactly match inventory')
    for op,n in [('ROR',118),('LOR',29)]:
        sites=inv['derived_'+op.lower()+'_implementation']['sites'];require(len(sites)==n,'derived site count')
        for site in sites.values():
            a,b=site['start'],site['end'];ta,tb=site['token_start'],site['token_end'];token=site['operator'].encode()
            require(source[ta:tb]==token and a<=site['left_span'][0]<site['left_span'][1]<=ta<tb<=site['right_span'][0]<site['right_span'][1]<=b,'typed operand/token span')
            require(len(site['alternatives'])==(5 if op=='ROR' else 1),'alternative count')
            for alt in site['alternatives']:
                require((op,a,b,source[a:b],source[a:ta]+alt.encode()+source[tb:b]) in keys,'single intended token replacement')
    control=saved['producer/isolated-parent-controls/result.json'];require(control['status']=='PASS' and len(control['results'])==8,'isolated controls report')
    for c in control['results']:
        require(type(c['exit_code']) is int and c['exit_code']==0 and expected['producer/'+c['file']]['sha256']==c['source_sha256'],'isolated control source/status')
    dedup=saved['correction-proof/LOR_DEDUP_DERIVATION.json']
    require(dedup['stock_records']==22 and dedup['derived_unique_sites']==29 and dedup['extra_distinct_sites']==7,'LOR dedup derivation')
    failed=saved['first-calibration-old64c/result.json']
    require(failed['classification']=='INCONCLUSIVE' and type(failed['exit_code']) is int and failed['exit_code']==2 and failed['semantic_credit'] is False,'old calibration remains inconclusive')
    require(failed['compile_exit_code']==0 and failed['pristine_before_sha256']==failed['final_pristine_sha256'] and len(failed['final_pristine_sha256'])==1246,'old restored source proof')
    require('mutant_tests' not in failed and 'control_after' not in failed,'no fabricated calibration phases')
    return {'status':'PASS','members':len(expected),'records':len(records),'counts':counts,'dependencies_verified':2,'scope':'Portable byte/source/token bindings; parent AST review retained. Calibration/score not accepted.'}

if __name__=='__main__':
    p=argparse.ArgumentParser(description=__doc__);p.add_argument('--root',type=Path,default=Path(__file__).resolve().parent);p.add_argument('--check-origins',action='store_true');a=p.parse_args()
    print(json.dumps(project(a.root,a.check_origins),indent=2))
