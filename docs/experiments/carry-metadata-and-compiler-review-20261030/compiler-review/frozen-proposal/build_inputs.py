#!/usr/bin/env python3
"""Prepare frozen files using byte reads only; never execute a compiler or native job."""
import hashlib
import json
from pathlib import Path
import shutil
import sys
sys.dont_write_bytecode=True
ROOT=Path(__file__).resolve().parent
SOURCE=Path('/Users/EBmic/membrane-solidity/.claude/worktrees/cs3-stage5-source-conservation')
PREP=SOURCE/'docs/experiments/carry-maturity-acceptance-checks/extra-regressions/PREPARATION.json'
PREP_SHA='38d846129540c5cfe5cd2c36dfb1b3e0f861b3c2694818f5fa02ad120f7a6953'
PAIRED=SOURCE/'docs/experiments/carry-paired-artifact-review-20261030/inputs'
MANIFEST_SHA='4d575a4030b9c86111e3114c5c16fc6053ac3c096da5f7adbbdcb999752325ad'
OLD=Path('/private/tmp/carry-l6-replay-restore-20261028-d12e7e05b16645c9a9e88c4e1778215e/pins')
MONITOR_SHA='07915a155e307eb47fa796264f52ee8f35d490f156832fad150eeae293a37b89'
HELPER_SHA='68dd3b6f654615563dc3c9c113ca6354340766ef1caf9192898e88bc6cc7a9de'
COMPILER=Path('/Users/EBmic/Library/Application Support/svm/0.8.28/solc-0.8.28')
COMPILER_SHA='81515b0e53deaa266d549545ccaac0a5a96e6d4e8201c77f673b2c710976d9ea'
FLOOR=2*1024**3
CAP=256*1024**2
INPUT_CAP=16*1024**2
LEDGER='contracts/vaults/CuratorCarryLedger.sol'
FACET='contracts/vaults/CuratorIncentiveFacet.sol'
FIELDS=['abi','metadata','storageLayout','ir','irOptimized','evm.bytecode.object',
    'evm.bytecode.sourceMap','evm.bytecode.linkReferences','evm.deployedBytecode.object',
    'evm.deployedBytecode.sourceMap','evm.deployedBytecode.linkReferences',
    'evm.deployedBytecode.immutableReferences','evm.methodIdentifiers']
def sha(data):return hashlib.sha256(data).hexdigest()
def need(test,message):
    if not test:raise RuntimeError(message)
def raw(path,expected=None,expected_bytes=None,cap=INPUT_CAP):
    need(path.is_file() and not path.is_symlink(),'missing or symlink '+str(path))
    need(path.stat().st_size<=cap,'read cap '+str(path))
    with path.open('rb') as f:data=f.read(cap+1)
    need(len(data)<=cap,'read cap '+str(path))
    if expected:need(sha(data)==expected,'SHA drift '+str(path))
    if expected_bytes is not None:need(len(data)==expected_bytes,'byte drift '+str(path))
    return data
def write(path,data):
    need(len(data)<=INPUT_CAP,'output file cap')
    if path.exists():
        need(raw(path)==data,'refuse nonmatching existing frozen file '+str(path));return
    need(shutil.disk_usage('/System/Volumes/Data').free>=FLOOR,'Data floor before write')
    need(sum(x.stat().st_size for x in ROOT.rglob('*') if x.is_file())+len(data)<=CAP,'aggregate cap')
    path.parent.mkdir(parents=True,exist_ok=True)
    with path.open('xb') as f:f.write(data)
    need(shutil.disk_usage('/System/Volumes/Data').free>=FLOOR,'Data floor after write')
def encode(x):return (json.dumps(x,indent=2,sort_keys=True)+'\n').encode()
def pin(path,data):return {'path':str(path),'bytes':len(data),'sha256':sha(data)}
def executable_pin(path,expected=None):
    need(path.is_file() and not path.is_symlink(),'nonregular executable')
    size=path.stat().st_size;need(size<=256*1024**2,'executable read bound')
    digest=hashlib.sha256();count=0
    with path.open('rb') as f:
        for chunk in iter(lambda:f.read(65536),b''):
            count+=len(chunk);need(count<=256*1024**2,'executable grew');digest.update(chunk)
    need(count==size,'executable changed during read')
    if expected:need(digest.hexdigest()==expected,'executable SHA mismatch')
    return {'path':str(path),'bytes':count,'sha256':digest.hexdigest()}
def main():
    need(not (ROOT/'PLAN.json').exists(),'PLAN already frozen; do not overwrite')
    origins=[]
    prep_bytes=raw(PREP,PREP_SHA);origins.append(pin(PREP,prep_bytes));prep=json.loads(prep_bytes)
    mbytes=raw(PAIRED/'manifest.json',MANIFEST_SHA);origins.append(pin(PAIRED/'manifest.json',mbytes));manifest=json.loads(mbytes)
    closure=sorted({key for edge in prep['import_edges'] for key in (edge['from'],edge['to'])}|set(prep['selected_roots']))
    need(len(closure)==126,'closure count')
    sources={};original_total=0
    for key in closure:
        expected=prep['original_files'][key];data=raw(SOURCE/key,expected['sha256'],expected['bytes'])
        original_total+=len(data);origins.append(pin(SOURCE/key,data));sources[key]={'content':data.decode('utf-8')}
    need(original_total==2431433,'closure bytes')
    configs={}
    for key in ('foundry.toml','remappings.txt','foundry.lock'):
        expected=prep['original_files'][key];data=raw(SOURCE/key,expected['sha256'],expected['bytes'])
        origins.append(pin(SOURCE/key,data));configs[key]=pin(SOURCE/key,data);write(ROOT/'configs'/key,data)
    saved={};payload={}
    for label in ('original','candidate'):
        saved[label]={};payload[label]={}
        for key,entry in manifest[label].items():
            data=raw(PAIRED/entry['path'],entry['sha256']);origins.append(pin(PAIRED/entry['path'],data))
            rel='saved/'+entry['path'];write(ROOT/rel,data);saved[label][key]=rel;payload[label][key]=data
    need(sources[LEDGER]['content'].encode()==payload['original']['ledger_source'],'original Ledger differs from saved source')
    metadata=json.loads(json.loads(payload['original']['facet_artifact'])['rawMetadata'])
    need(metadata['compiler']['version']=='0.8.28+commit.7893614a','compiler version')
    settings=dict(metadata['settings']);settings.pop('compilationTarget')
    need(settings=={'remappings':metadata['settings']['remappings'],'optimizer':{'enabled':True,'runs':200},
        'metadata':{'bytecodeHash':'ipfs'},'evmVersion':'prague','libraries':{},'viaIR':True},'unexpected settings')
    need(len(settings['remappings'])==7,'remapping count')
    settings['outputSelection']={'*':{'':['ast']},LEDGER:{'CuratorCarryLedger':FIELDS},FACET:{'CuratorIncentiveFacet':FIELDS}}
    for label in ('original','candidate'):
        pair_sources={key:dict(value) for key,value in sources.items()}
        pair_sources[LEDGER]={'content':payload[label]['ledger_source'].decode('utf-8')}
        write(ROOT/(label+'.input.json'),encode({'language':'Solidity','sources':pair_sources,'settings':settings}))
    monitor=raw(OLD/'guard.py',MONITOR_SHA);helper=raw(OLD/'helper.py',HELPER_SHA)
    write(ROOT/'monitor.py',monitor);write(ROOT/'historical-helper.py',helper)
    executables=[executable_pin(COMPILER,COMPILER_SHA)]
    for path in (Path('/bin/ps'),Path('/usr/bin/memory_pressure'),Path('/usr/sbin/sysctl'),Path(sys.executable).resolve()):
        executables.append(executable_pin(path))
    files={}
    for path in sorted(ROOT.rglob('*')):
        if path.is_file():
            need('__pycache__' not in path.parts,'unexpected bytecode cache');data=raw(path)
            files[str(path.relative_to(ROOT))]={'bytes':len(data),'sha256':sha(data)}
    plan={'status':'PREPARED_NOT_EXECUTED','source_root':str(SOURCE),'source_head':'15e9203459bbe7ffb89d8c591ca1821abebac49a',
        'compiler':str(COMPILER),'compiler_version_expected':'0.8.28+commit.7893614a',
        'settings':settings,'source_count':126,'original_source_bytes':original_total,
        'bounds':{'disk_free_floor_bytes':FLOOR,'aggregate_package_bytes':CAP,'stdout_bytes_each':64*1024**2,
            'stderr_bytes_each':8*1024**2,'input_bytes_each':INPUT_CAP,'paired_seconds':600,
            'owned_group_rss_bytes':2*1024**3,'prelaunch_free_memory_percent':25,'live_free_memory_percent':15},
        'origin_pins':origins,'executables':executables,'package_files':files,'saved_artifacts':saved,
        'historical_invocation_recovered':False,'missing_historical_details':['outputSelection','debug','optimizer details expansion'],
        'expected_contract_fields':FIELDS,'expected_source_fields':['id','ast'],
        'hypotheses':{'H1':'Both fresh compiler outputs complete with exact126 AST/source provenance and declared contract fields',
            'H2':'All four fresh creation/runtime objects match their independently saved original/candidate objects exactly',
            'H3':'Fresh candidate facet deployed runtime template bytes minus fresh original equals +598'},
        'interpretation':'Settings/Prague rejection, incomplete output, cancellation, bound breach or pin drift => INCONCLUSIVE. Complete nonmatching saved objects or delta => hypothesis REFUTED. No silent fallback.',
        'strict_json':'Reject duplicate keys, NaN/Infinity/-Infinity, overflow floats and numeric-parser ValueError.',
        'terminal_authentication':'Raw equality booleans/deltas remain observations. Publish hypothesis classifications only after post-pins, all-group cleanup, cancellation seal and shared deadline checks. Any terminal failure invalidates dependent labels.',
        'paired_deadline_covers':['both compiler phases','output validation','comparison','post-pin verification','final group checks','cancellation seal','terminal acceptance'],
        'aggregate_byte_enforcement':'Parent writes and pipe retention bounded before each write; child TMPDIR/package growth sampled during execution, including quiet execution. Sampling can observe and abort an already-over-cap child write.',
        'receipt_acceptance_boundary':'Bounded provisional RESULT.pending.json is unaccepted. Serialization, write, postwrite disk, renewed pins/groups, aggregate cap, shared deadline and cancellation checks precede atomic rename to RESULT.json. No fallible checks after acceptance. Publication failure removes pending and invalidates dependent labels.',
        'receipt_acceptance_timing':'Last eligibility cutoff is immediately before atomic rename, after receipt I/O. OS scheduling/rename return/exit may follow the sampled cutoff. elapsed_seconds describes terminal preparation; no hard real-time or power-loss durability claim.',
        'actual_group_control_oracle':'Saved unmocked pinned ps probe + parse_processes; retain all actual PID/PGID members for exact launched groups. Override RSS only for explicit RSS fixture. Actual TERM/KILL unchanged. Separate bounded descendant-visibility cleanup does not prove monitor.stop_group handles dead-leader descendants.',
        'primary_documentation':['https://docs.soliditylang.org/en/v0.8.28/using-the-compiler.html#input-description',
            'https://docs.soliditylang.org/en/v0.8.28/using-the-compiler.html#output-description',
            'https://docs.soliditylang.org/en/v0.8.28/metadata.html']}
    write(ROOT/'PLAN.json',encode(plan))
    print(json.dumps({'plan_sha256':sha((ROOT/'PLAN.json').read_bytes()),'source_count':126,'original_source_bytes':original_total,'compiler_run':False}))
if __name__=='__main__':main()
