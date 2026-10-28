#!/usr/bin/env python3
"""Standalone bounded payload/source-map/receipt-pin verification; no native execution."""
import argparse
import hashlib
import json
from pathlib import Path
import tarfile

FILE_CAP=32*1024**2
TOTAL_CAP=512*1024**2
ARCHIVE_CAP=64*1024**2
EXTERNAL_EXECUTABLES={'/Users/EBmic/.foundry/bin/forge','/bin/ps','/usr/bin/memory_pressure','/usr/sbin/sysctl','/Users/EBmic/Library/Application Support/svm/0.8.28/solc-0.8.28'}


def verify(archive,manifest,check_origins=False,project_checks=True):
    if archive.stat().st_size>=ARCHIVE_CAP:raise ValueError('archive cap')
    expected={x['member']:x for x in manifest['members']}
    if len(expected)!=len(manifest['members']):raise ValueError('duplicate manifest member')
    h=hashlib.sha256()
    with archive.open('rb') as f:
        for b in iter(lambda:f.read(65536),b''):h.update(b)
    if h.hexdigest()!=manifest['archive']['sha256'] or archive.stat().st_size!=manifest['archive']['bytes']:raise ValueError('archive identity')
    seen=set();total=0;saved={};origins={x['origin']:x for x in manifest['members']}
    with tarfile.open(archive,'r|gz') as tar:
        for member in tar:
            name=member.name
            if not member.isfile() or Path(name).is_absolute() or '..' in Path(name).parts or name in seen or name not in expected:raise ValueError('unsafe/unexpected member')
            x=expected[name];seen.add(name);total+=member.size
            if member.size>FILE_CAP or total>TOTAL_CAP:raise ValueError('payload budget')
            if (member.mode,member.uid,member.gid,member.uname,member.gname,member.mtime)!=(420,0,0,'','',0) or member.size!=x['bytes']:raise ValueError('header/length')
            digest=hashlib.sha256();capture=name=='frozen-epoch/PINS.json' or (name.startswith('posthoc-runs/') and name.endswith('/result.json')) or (name.startswith('native/') and name.endswith('/result.json'))
            content=bytearray() if capture else None
            with tar.extractfile(member) as f:
                for b in iter(lambda:f.read(65536),b''):
                    digest.update(b)
                    if capture:content.extend(b)
            if digest.hexdigest()!=x['sha256']:raise ValueError('member hash')
            if name.startswith('objects/') and Path(name).name!=x['sha256']:raise ValueError('object filename')
            if capture:saved[name]=json.loads(content)
            if check_origins:
                origin=Path(x['origin']);dh=hashlib.sha256()
                if not origin.is_file() or any(p.is_symlink() for p in (origin,*origin.parents)):raise ValueError('origin nonregular')
                with origin.open('rb') as f:
                    for b in iter(lambda:f.read(65536),b''):dh.update(b)
                if origin.stat().st_size!=x['bytes'] or dh.hexdigest()!=x['sha256']:raise ValueError('origin changed')
    if seen!=set(expected) or total!=manifest['archive']['payload_bytes'] or len(seen)!=manifest['archive']['member_count']:raise ValueError('incomplete archive')
    if project_checks:
        pins=saved['frozen-epoch/PINS.json']
        for variant,files in pins['variants'].items():
            if len(files)!=1287 or sum(x.startswith('lib/') for x in files)!=1231:raise ValueError('input inventory')
            for item in files.values():
                obj=expected.get('objects/'+item['sha256'])
                if not obj or obj['bytes']!=item['bytes']:raise ValueError('source object missing')
            for mode in ['ordinary','ir']:
                prefix='native/'+mode+'-'+variant+'-';runs=[n.split('/')[1] for n in seen if n.startswith(prefix) and n.endswith('/result.json')]
                if len(runs)!=1:raise ValueError('native receipt selection')
                run=runs[0];result=saved['native/'+run+'/result.json']
                if type(result.get('test_process_exit_code')) is not int or result['test_process_exit_code']!=0:raise ValueError('native test status')
                if result.get('before_sha256')!={k:v['sha256'] for k,v in files.items()} or result.get('after_sha256')!=result['before_sha256']:raise ValueError('native source proof')
                if result.get('owned_groups_confirmed_gone') is not True or result.get('terminal_cancellation_cutoff_sealed') is not True:raise ValueError('native cleanup')
                artifacts=[n for n in seen if n.startswith('native/'+run+'/out/') and '/build-info/' not in n]
                if len(artifacts)!=251:raise ValueError('all251 outputs missing')
                if mode=='ordinary' and (type(result.get('exit_code')) is not int or result['exit_code']!=0):raise ValueError('ordinary status')
                if mode=='ir' and (type(result.get('exit_code')) is not int or result['exit_code']!=2 or not result.get('error','').startswith('ValueError: JSON exceeds bound: ')):raise ValueError('original IR refusal not retained')
            matches=[v for n,v in saved.items() if n.startswith('posthoc-runs/') and n.endswith('/result.json') and v.get('variant')==variant]
            if len(matches)!=1:raise ValueError('posthoc receipt selection')
            result=matches[0]
            if type(result.get('exit_code')) is not int or result['exit_code']!=0 or result.get('comparison_count')!=251 or result.get('ordinary_fields_exact') is not True or result.get('posthoc_validation_complete') is not True or result.get('owned_children_confirmed_gone') is not True or result.get('terminal_cancellation_cutoff_sealed') is not True or result.get('upstream_wrapper_exit')!=2:raise ValueError('posthoc status')
            for origin,digest in result['current_byte_pins'].items():
                item=origins.get(origin)
                if item is None:
                    if origin not in EXTERNAL_EXECUTABLES:raise ValueError('unretained pin: '+origin)
                elif item['sha256']!=digest:raise ValueError('posthoc bound pin differs')
        if pins['missing_historical_artifacts']['original']!=109 or pins['missing_historical_artifacts']['candidate']!=109:raise ValueError('historical reference limit omitted')
    return {'members':len(seen),'payload_bytes':total,'project_checks':project_checks,'origins_checked':check_origins,'scope':'Payload and complete source/receipt pin consistency; not new compiler/EVM or independent IR cause proof'}

if __name__=='__main__':
    p=argparse.ArgumentParser(description=__doc__);p.add_argument('--root',type=Path,default=Path(__file__).resolve().parent);p.add_argument('--check-origins',action='store_true');a=p.parse_args()
    print(json.dumps(verify(a.root/'evidence.tar.gz',json.loads((a.root/'EVIDENCE_MANIFEST.json').read_bytes()),a.check_origins),indent=2))
