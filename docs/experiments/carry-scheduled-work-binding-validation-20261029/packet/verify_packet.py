#!/usr/bin/env python3
"""Offline review-evidence verification. No compiler, prover, subprocess or original-path reads."""
import argparse,gzip,hashlib,io,json,pathlib,re,tarfile,types
CORE_SHA='aa1ee58a323e08c2e41b7946f79d973a0525188d932cae491268b5ecf20ead65'
EXEC_SHA='d5e7de734c82c8fd5f016e679aff94b28f8b432b0336253454884dcf1d985a6c'
PARSER_SHA='2819f8c913f39cc314ad8da42aef23c3d0daa0b2e3013005cfce4202387eb717'
FOCUSED_SHA='d180502424b20f8b06256b533307ef3935f0c19af29f0262f18358b71ba1517b'
FUZZ_SHA='a67cba9ab455b264963aaa1107ad8f1929b618ef49f75d0b1ab565d99f7f1b25'
MODEL_SHA='c22da1decbf90609977d76640cf17d1cc60f53ce6d0a26ab6681272ead99a050'
RECORD_PINS={'epochs/native70/result.json':'d36bfbda709f129e7d38708526f079e87df128c51b9109cea3f1413df4b34aab','epochs/native80k/result.json':'e60b0e75cd5a182045d4f3563b2585b597532bdfe618f3da9bdadd1f3d6ae4b8','epochs/native80k/POSTHOC53_IDENTITY.json':'19aff3b5a3619d5877317c123f7751dbf8adcff90331e2bad284f77d241066de','epochs/failed69/result.json':'0cb0c196d380257e3da40b34b846b94a2328cafb972d76e46bf44d17c999aedf','formal-history/typecheck-failed21d/result.json':'2ea10b022c69eb33f76c91e821b1666ebe0e988275f14cafa3cf5fd0dcdfa3fa','formal-history/resource-stop83a/result.json':'83a498ddd8924759e952ca6593ffff4d1bc45ea9636f9381bc19c86b920f9461','formal-current/result.json':'553d3eebf6efee93bda504ab9a25fe1ba46c51c73198429f53c1197a2e8323ce'}
SOURCE_PATHS={'contracts/lib/KeeperScheduledWorkBinding.sol','test/helpers/KeeperScheduledWorkExecutionHarness.sol','test/KeeperScheduledWorkBinding.t.sol','docs/CS3-KEEPER-SCHEDULED-WORK-BINDING.md','specs/lean/MembraneSpec/Keeper/ScheduledWorkBinding.lean','specs/quint/solidity_lift/keeper_scheduled_work_binding.qnt','test/KeeperScheduledWorkBindingProperties.t.sol','halmos/KeeperScheduledWorkBinding.t.sol','scripts/selector-conformance.json'}
PRODUCTION={'KeeperScheduledWorkBinding':'contracts/lib/KeeperScheduledWorkBinding.sol','ScheduledOneShot4626':'contracts/vaults/ScheduledOneShot4626.sol','ScheduledOneShot4626Factory':'contracts/vaults/ScheduledOneShot4626Factory.sol','AsyncExitLedger':'contracts/vaults/AsyncExitLedger.sol','KeeperWorkRootLedger':'contracts/vaults/KeeperWorkRootLedger.sol'}
TESTS={'KeeperScheduledWorkBindingTest':'test/KeeperScheduledWorkBinding.t.sol','KeeperScheduledWorkBindingProperties':'test/KeeperScheduledWorkBindingProperties.t.sol','ScheduledOneShot4626FamilyTest':'test/ScheduledOneShot4626Family.t.sol','AsyncExitLedgerTest':'test/AsyncExitLedger.t.sol','KeeperWorkRootLedgerTest':'test/KeeperWorkRootLedger.t.sol'}
def need(ok,msg):
    if not ok:raise ValueError(msg)
def digest(data):return hashlib.sha256(data).hexdigest()
def canonical(value):return json.dumps(value,sort_keys=True,separators=(',',':'),allow_nan=False).encode()
def same(a,b):return canonical(a)==canonical(b)
def pairs(rows):
    out={}
    for k,v in rows:need(k not in out,'duplicate JSON key');out[k]=v
    return out
def json_bytes(data):return json.loads(data,object_pairs_hook=pairs,parse_constant=lambda x:(_ for _ in ()).throw(ValueError('nonfinite JSON')))
def integer(value,expected):return type(value) is int and value==expected
def physical(path):need(path.is_file() and not any(p.is_symlink() for p in (path,*path.parents)),'nonphysical packet file')
class CappedReader:
    def __init__(self,stream,cap):self.stream,self.cap,self.count=stream,cap,0
    def read(self,size=-1):
        value=self.stream.read(size);self.count+=len(value);need(self.count<=self.cap,'decompressed archive bound');return value

def canonical_member(member):
    name=pathlib.PurePosixPath(member.name)
    need(not name.is_absolute() and '..' not in name.parts and str(name)==member.name,'noncanonical relative tar name')
    need(member.type==tarfile.REGTYPE and member.uid==member.gid==member.mtime==0 and member.mode==0o644 and member.uname==member.gname=='' and member.linkname=='' and member.devmajor==member.devminor==0,'noncanonical regular tar metadata')
    need(set(member.pax_headers)<= {'path'} and ('path' not in member.pax_headers or member.pax_headers['path']==member.name),'unapproved PAX metadata')

def retained_small(name,row):
    return not(name.startswith(('failed227/','success85/')) or row.get('role') in {'actual-settings-baseline','actual53-full-BI','actual53-eight-artifacts','retention-only-unselected-compiler-output'})

class ArchiveData(dict):
    def __init__(self):super().__init__();self.locations={};self.hashes={}
    def merge(self,other):
        need(not set(self.locations)&set(other.locations),'cross-archive duplicate members')
        self.update(other);self.locations.update(other.locations);self.hashes.update(other.hashes)
    def lazy(self,name):
        path,row,signature=self.locations[name];physical(path);s=path.stat();need((s.st_dev,s.st_ino,s.st_size,s.st_mtime_ns,s.st_ctime_ns)==signature,'archive changed after stream verification')
        with tarfile.open(path,'r|gz') as tar:
            for member in tar:
                if member.name!=name:continue
                canonical_member(member);need(member.size==row['bytes'],'lazy member size differs');data=tar.extractfile(member).read()
                need(digest(data)==self.hashes[name],'lazy member hash differs');return data
        raise ValueError('verified lazy member disappeared')

def read_archive(path,expected_sha,rows,raw_cap=128*1024**2):
    physical(path);need(path.stat().st_size<=32*1024**2 and digest(path.read_bytes())==expected_sha,'archive hash/size mismatch')
    with path.open('rb') as head:header=head.read(10)
    need(len(header)==10 and header[:2]==b'\x1f\x8b' and header[4:8]==b'\0\0\0\0' and not header[3]&8,'gzip metadata differs')
    expected={r['member']:r for r in rows};need(len(expected)==len(rows),'duplicate expected member');out=ArchiveData();names=[];s=path.stat();signature=(s.st_dev,s.st_ino,s.st_size,s.st_mtime_ns,s.st_ctime_ns)
    for name in expected:
        normalized=pathlib.PurePosixPath(name);need(not normalized.is_absolute() and '..' not in normalized.parts and str(normalized)==name,'noncanonical expected member name')
    with gzip.open(path,'rb') as gz:
        stream=CappedReader(gz,raw_cap)
        with tarfile.open(fileobj=stream,mode='r|') as tar:
            for member in tar:
                need(not tar.pax_headers,'global PAX headers forbidden');canonical_member(member)
                need(member.name in expected and member.name not in out.locations,'unexpected/duplicate tar member')
                row=expected[member.name];need(integer(member.size,row['bytes']) and member.size<=128*1024**2,'member size differs')
                keep=retained_small(member.name,row);parts=[];h=hashlib.sha256();source=tar.extractfile(member)
                for chunk in iter(lambda:source.read(65536),b''):
                    h.update(chunk)
                    if keep:parts.append(chunk)
                need(h.hexdigest()==row['sha256'],'member bytes/hash differ')
                if keep:out[member.name]=b''.join(parts)
                out.locations[member.name]=(path,row,signature);out.hashes[member.name]=h.hexdigest();names.append(member.name)
        while stream.read(65536):pass
    need(set(out.locations)==set(expected) and names==sorted(expected),'missing/unsorted members');return out

class Text:
    def __init__(self,data):self.data=data
    def read_text(self):return self.data.decode('utf-8')
    def stat(self):return types.SimpleNamespace(st_size=len(self.data))
class Store:
    def __init__(self,data):self.data=data
    def get(self,key):
        if key in self.data:return self.data[key]
        need(isinstance(self.data,ArchiveData) and key in self.data.locations,'missing raw evidence: '+key);return self.data.lazy(key)
    def hash(self,key):
        if isinstance(self.data,ArchiveData) and key in self.data.hashes:return self.data.hashes[key]
        return digest(self.get(key))
    def j(self,key):return json_bytes(self.get(key))
    def module(self,key,pin,name):
        source=self.get(key);need(digest(source)==pin,'pure predicate module pin differs')
        module=types.ModuleType('packet_pure_'+name);module.__file__=str(pathlib.Path(__file__).parent/'embedded'/key)
        exec(compile(source,module.__file__,'exec'),module.__dict__);return module
    def model_dir(self,prefix):
        store=self
        class Directory:
            def __truediv__(self,name):return Text(store.get(prefix+'/'+name))
        return Directory()

def history(record,wrapper):
    need(integer(record.get('exit_code'),wrapper),'historical wrapper status differs')
    need(record.get('resource_abort') is False and record.get('timed_out') is False and record.get('identity_error') is None,'historical resource/identity failure')
    need(record.get('owned_groups_confirmed_gone') is True and record.get('terminal_cancellation_cutoff_sealed') is True and not record.get('cleanup_unresolved_groups'),'historical cleanup/cancellation incomplete')
    need(integer(record.get('cancellation_signal_count'),0),'historical cancellation')
    if wrapper:need(record.get('classification')=='inconclusive','historical failed wrapper promoted')
def check_artifact(strict,artifact,compiled,empty):
    need(type(artifact.get('abi')) is list and type(compiled.get('abi')) is list and type(artifact.get('storageLayout')) is dict,'ABI/layout shape differs')
    need('storageLayout' not in compiled or type(compiled['storageLayout']) is dict,'compiled layout shape differs')
    strict.artifact_matches_contract(artifact,compiled,empty_declared_layout=empty)
def settings(sources,config,baseline):
    observed=baseline['settings'];need(set(observed)=={'remappings','optimizer','metadata','outputSelection','evmVersion','viaIR','libraries'},'baseline setting keys differ')
    bridge={'remappings':config['remappings'],'optimizer':{'enabled':config['optimizer'],'runs':config['optimizer_runs']},'metadata':{'useLiteralContent':config['use_literal_content'],'bytecodeHash':config['bytecode_hash'],'appendCBOR':config['cbor_metadata']},'evmVersion':config['evm_version'],'viaIR':config['via_ir'],'libraries':{}}
    need(same({k:v for k,v in observed.items() if k!='outputSelection'},bridge),'typed codegen/config baseline differs')
    selection=observed['outputSelection'];need(type(selection) is dict and selection,'baseline output template missing');template=next(iter(selection.values()));need(all(same(v,template) for v in selection.values()),'nonuniform observed output template')
    return dict(observed,outputSelection={name:template for name in sorted(sources)})
def configs(store,prefix,strict):
    default=store.j('verifier-dependencies/config-default.json');native=store.j('verifier-dependencies/config-native.json')
    actual={label:store.j(prefix+'/'+label+'.stdout') for label in ('config-default','config-native','config-diagnostic')}
    for key,expected in [('config-default',default),('config-native',native),('config-diagnostic',dict(native,extra_output=['storageLayout']))]:strict.validate_effective_config(actual[key],expected)
    return actual

def compiler(store,doc,plan,config,artifacts,core,strict,baseline):
    graph=plan['compiler_sources'];hashes={name:plan['files'][name]['sha256'] for name in graph}
    proof=core.source_proof(doc,hashes,settings(graph,config,baseline),[baseline['solcVersion'],baseline['solcLongVersion']])
    for name in graph:
        need(type(doc['output']['sources'][name]['ast']) is dict and doc['output']['sources'][name]['ast'].get('absolutePath')==name,'AST object/path differs')
        need(doc['input']['sources'][name]['content'].encode()==store.get('physical-sources/'+name),'compiler bytes differ from conserved physical source')
    targets=dict(PRODUCTION,**{cls:rel for cls,rel in TESTS.items() if rel in graph});need(set(targets)==set(artifacts),'compiled artifact identity set differs');declared=plan.get('declared_suite_tests',plan['expected_suite_tests'])
    for cls,source in targets.items():
        artifact=store.j(artifacts[cls]);compiled=doc['output']['contracts'][source][cls];ast=doc['output']['sources'][source]['ast'];nodes=[n for n in ast['nodes'] if n.get('nodeType')=='ContractDefinition' and n.get('name')==cls]
        need(len(nodes)==1 and nodes[0].get('abstract') is False,'compiled concrete class absent')
        if cls in declared:
            bodies=[n for n in nodes[0]['nodes'] if n.get('nodeType')=='FunctionDefinition' and n.get('name','').startswith('test')]
            need(same(sorted(n['name'] for n in bodies),sorted(declared[cls])) and all(type(n.get('body')) is dict and n.get('implemented') is True and n.get('visibility') in ('public','external') for n in bodies),'declared test names/body differ')
        empty=strict.compiler_ast_has_empty_declared_layout(doc,source,cls);check_artifact(strict,artifact,compiled,empty)
        need(same(json_bytes(artifact['rawMetadata'])['settings']['compilationTarget'],{source:cls}),'artifact compilationTarget differs');del artifact
    return {'sources':len(graph),'artifacts':len(targets),'settings_sha256':proof['settings_sha256']}

def raw_native(store,prefix,record,expected,parser,runner,pins,wrapper):
    history(record,wrapper);need(integer(record.get('test_process_exit_code'),0),'native test failed')
    phases=record['phases'];need([p['label'] for p in phases]==['config-default','config-native','config-diagnostic','forge-test'] and all(integer(p.get('exit_code'),0) for p in phases),'native phase outcomes differ')
    for phase in phases:
        for suffix in ('stdout','stderr'):need(digest(store.get(prefix+'/'+phase['label']+'.'+suffix))==phase[suffix+'_sha256'],'raw native/config phase bytes differ')
    need(same(record['command'],runner.build_test_command(pins,pathlib.Path(phases[-1]['cwd']))) and same(record['command'],phases[-1]['command']),'retained native command differs')
    return parser.parse_selected(Text(store.get(prefix+'/forge-test.stdout')),expected)

def reviewed_graph(before,after):
    omitted={'test/AsyncExitLedger.t.sol','test/KeeperWorkRootLedger.t.sol'}
    need(len(before)==55 and len(set(before))==55 and omitted<=set(before) and len(after)==53 and len(set(after))==53 and set(after)==set(before)-omitted,'reviewed53 pruning differs')
def trace_shape(stage):
    need(type(stage.get('trace')) is list and len(stage['trace'])==31 and all(type(s) is dict and s.get('kind')=='app' and s.get('opcode')=='Rec' and type(s.get('args')) is list and s['args'] for s in stage['trace']),'saved31-state trace shape differs')
    return 31

def model_measurements(store,module):
    prefix='formal-current';record=store.j(prefix+'/result.json');history(record,0)
    need(record['classification']=='stage-a-measurements-complete-parent-review-required' and record['runner_sha256']==MODEL_SHA,'Stage A status/runner differs')
    need(same(record['before_sha256'],record['after_sha256']) and len(record['before_sha256'])==15 and same(record['before_sha256'],{k:v['sha256'] for k,v in record['metadata']['pins'].items()}),'reported fifteen tool/source identities differ')
    for key,pin in record['evidence_sha256'].items():need(digest(store.get(prefix+'/'+key))==pin,'model raw evidence differs')
    need(digest(store.get(prefix+'/project/keeper_scheduled_work_binding.qnt'))==record['before_sha256']['model'],'model source differs')
    need(record['before_sha256']['model']=='eeb5060fff21a8b9960bb13bf612d030792d3d323e4abe680021f61ae02612e3','unexpected current model')
    for key,member in [('runner','formal-current/runner.py'),('hook','formal-current/runtime-hook.cjs'),('guard','verifier-dependencies/guard.py'),('helper','verifier-dependencies/helper.py'),('validator_controls','formal-current/original-validator-controls.py')]:need(digest(store.get(member))==record['before_sha256'][key],'retained model helper/pin differs')
    package=record['metadata']['package'];need(integer(package['files'],4664) and integer(package['bytes'],28253057) and package['sha256']=='f874ae63b40ed6e64054a178589ba1f21124d5733d2b29706c73ae24dbbe8965','reported package aggregate differs')
    phases=record['phases'];need([p['label'] for p in phases]==['typecheck','directed','simulation'] and all(integer(p.get('exit_code'),0) for p in phases),'model phase outcome differs')
    for phase in phases:
        for suffix in ('stdout','stderr'):need(digest(store.get(prefix+'/'+phase['label']+'.'+suffix))==phase[suffix+'_sha256'],'model stdout/stderr changed')
    need(all('--seed=0x20261029' in phase['command'] and '--backend=rust' in phase['command'] for phase in phases[1:]) and '--match=Test$' in phases[1]['command'] and '--max-samples=100' in phases[1]['command'],'model directed seed/backend/flags differ')
    need('--max-samples=10000' in phases[2]['command'] and '--max-steps=30' in phases[2]['command'] and '--n-threads=1' in phases[2]['command'] and '--invariant=safety' in phases[2]['command'],'model simulation flags differ')
    # Only filesystem access is adapted; exact pinned predicate bodies are unchanged.
    module.read_json=lambda path:module.strict_json(path.read_text())
    observed={label:module.validate(store.model_dir(prefix),record['metadata'],label) for label in ('typecheck','directed','simulation')}
    need(same(observed,record['validated']),'model measured outcomes differ')
    simulation=store.j(prefix+'/simulation.json');trace_shape(simulation)
    need(same(observed['simulation']['trace_statistics'],{'averageTraceLength':31.0,'maxTraceLength':31,'minTraceLength':31}),'trace observations differ')
    need(list(observed['simulation']['witness_counts'].values())==[1195,435,39,0],'witness observations differ')
    runtime=[module.strict_json(line) for line in store.get(prefix+'/runtime.jsonl').decode().splitlines()];need(same(runtime,record['runtime_metadata']) and len(runtime)==3,'runtime hook records differ')
    need(all(r['versions']['node']=='23.5.0' and r['quint']=='0.32.0' and r['evaluatorMetadataVersion']=='v0.6.0' for r in runtime),'runtime versions differ')
    return {'directed_tests':18,'samples_each':100,'simulation_samples':10000,'maximum_steps':30,'trace_states':31,'witness_counts':[1195,435,39,0],'qualification':'bounded observations only; zero is not reachability evidence; no symbolic/Lean/Halmos/Apalache proof','reported_package_identity':record['metadata']['package']}

def verify(root,manifest_sha):
    root=pathlib.Path(root);path=root/'MANIFEST.json';physical(path);raw=path.read_bytes();need(len(raw)<=8*1024**2 and digest(raw)==manifest_sha,'packet manifest pin differs');manifest=json_bytes(raw)
    need(set(manifest['portable_files'])=={'verify_packet.py','test_verify_packet.py','README.md'},'portable source inventory differs')
    for name,row in manifest['portable_files'].items():
        file=root/name;physical(file);need(file.stat().st_size==row['bytes'] and digest(file.read_bytes())==row['sha256'],'portable verifier/control source differs')
    need(len(manifest['archives'])==2 and {a['path'] for a in manifest['archives']}=={'binding-review-content.tar.gz','dependencies/focused70-and-failed227-outputs.tar.gz'},'two exact packet archives required')
    data=ArchiveData()
    for arc in manifest['archives']:
        name=pathlib.PurePosixPath(arc['path']);need(not name.is_absolute() and '..' not in name.parts,'unsafe archive filename');part=read_archive(root/str(name),arc['sha256'],arc['members']);data.merge(part);del part
    store=Store(data)
    for key,pin in RECORD_PINS.items():need(digest(store.get(key))==pin,'frozen historical record differs: '+key)
    need(len(manifest['publication_sources'])==9 and {r['relative_path'] for r in manifest['publication_sources']}==SOURCE_PATHS,'exact nine publication sources required')
    published={}
    for source in manifest['publication_sources']:
        rel=pathlib.PurePosixPath(source['packet_path']);need(not rel.is_absolute() and '..' not in rel.parts,'unsafe source path');file=root/str(rel);physical(file);need(file.stat().st_size==source['bytes'] and digest(file.read_bytes())==source['sha256'],'published source differs');published[source['relative_path']]=file.read_bytes()
    need(digest(published['contracts/lib/KeeperScheduledWorkBinding.sol'])=='a09089f57eb734f11249a61d3166d3c58ce0ace01076e0a539f0c48f1b362cb3' and digest(store.get('reference-sources/canonical-CuratorCarryLedger.sol'))=='fec1a31a6931c482f8c92aca32c366a65790624b949a8c1a4ce581c232b7cba8','unchanged library/Ledger reference differs')
    for rel,value in published.items():
        if 'physical-sources/'+rel in store.data:need(value==store.get('physical-sources/'+rel),'published native source differs from executed bytes')
    core=store.module('strict-proof/mutation_core.py',CORE_SHA,'core');strict=store.module('strict-proof/run_one_mutant.py',EXEC_SHA,'executor');strict.core=core
    parser=store.module('verifier-dependencies/selected-results-parser.py',PARSER_SHA,'parser');focused=store.module('prepared-replay-provenance/carry-scheduled-binding-focused-validation.py',FOCUSED_SHA,'focused');fuzz=store.module('prepared-replay-provenance/carry-scheduled-binding-fuzz10k-validation.py',FUZZ_SHA,'fuzz')
    pins=store.j('provenance/vendor-and-tool-pins.json')['pins'];plan70=store.j('prepared-replay-provenance/carry-scheduled-binding-focused-validation-frozen-plan.json');old80=store.j('prepared-replay-provenance/carry-scheduled-binding-fuzz10k-validation-frozen-plan.json');plan80=store.j('prepared-replay-provenance/carry-scheduled-binding-fuzz10k-reviewed53-frozen-plan.json')
    need(len(plan70['files'])==1249 and len(plan80['files'])==1250 and same(old80['files'],plan80['files']),'physical namespace scope differs')
    for rel,item in plan80['files'].items():need(digest(store.get('physical-sources/'+rel))==item['sha256'] and len(store.get('physical-sources/'+rel))==item['bytes'],'physical1250 source bytes differ')
    reviewed_graph(old80['compiler_sources'],plan80['compiler_sources'])
    ret=store.j('dependencies/FOCUSED_OUTPUT_RETENTION_MANIFEST.json');lookup={r['origin']:r['member'] for r in ret['selected']};facts={}
    baseline_doc=store.j('verifier-dependencies/settings-baseline-full-BI.json');baseline={'settings':baseline_doc['input']['settings'],'solcVersion':baseline_doc['solcVersion'],'solcLongVersion':baseline_doc['solcLongVersion']};del baseline_doc
    for label,plan,runner,wrapper in [('native70',plan70,focused,0),('native80k',plan80,fuzz,2)]:
        prefix='epochs/'+label;record=store.j(prefix+'/result.json');expected={rel:item['sha256'] for rel,item in plan['files'].items()}
        for key in ('origins_before_sha256','origins_after_copy_sha256','origins_after_sha256','copied_sha256','copied_after_sha256'):need(same(record[key],expected),'historical physical-source conservation differs')
        for rel,pin in expected.items():need(digest(store.get('physical-sources/'+rel))==pin,'epoch source byte conservation differs')
        actual=configs(store,prefix,strict);results=raw_native(store,prefix,record,plan['expected_suite_tests'],parser,runner,pins,wrapper)
        if label=='native70':
            saved=record['compiled_identity'];need(store.hash(lookup[saved['build_info']['path']])==saved['build_info']['sha256'],'native70 retained BI differs')
            for a in saved['selected_artifacts'].values():need(store.hash(lookup[a['path']])==a['sha256'],'native70 artifact differs')
            doc=store.j(lookup[saved['build_info']['path']]);artifacts={cls:lookup[a['path']] for cls,a in saved['selected_artifacts'].items()};need(sum(len(v) for v in results.values())==70,'native70 names differ')
        else:
            post=store.j(prefix+'/POSTHOC53_IDENTITY.json');need(post['original_receipt_sha256']==digest(store.get(prefix+'/result.json')) and post['original_wrapper_classification']=='inconclusive' and integer(post['original_wrapper_exit_code'],2),'posthoc relabeled old wrapper')
            need(same(post['executed_named_results'],results) and same(post['compiler_sources'],plan['compiler_sources']) and post['physical_files_conserved']==1250,'posthoc execution/source binding differs')
            need(post['reviewed_plan_sha256']==digest(store.get('prepared-replay-provenance/carry-scheduled-binding-fuzz10k-reviewed53-frozen-plan.json')) and post['reviewed_reader_sha256']==digest(store.get('prepared-replay-provenance/carry-scheduled-binding-fuzz10k-reviewed53-validation.py')) and post['original_runner_sha256']==FUZZ_SHA and post['original_plan_sha256']==digest(store.get('prepared-replay-provenance/carry-scheduled-binding-fuzz10k-validation-frozen-plan.json')),'posthoc reader/plan chain differs')
            need(store.hash(prefix+'/compiler/build-info.json')==post['compiler_artifact_identity']['build_info']['sha256'],'posthoc BI differs')
            for cls,a in post['compiler_artifact_identity']['selected_artifacts'].items():need(store.hash(prefix+'/compiler/artifacts/'+cls+'.json')==a['sha256'],'posthoc artifact differs')
            fuzz.validate_fuzz_runs(results);doc=store.j(prefix+'/compiler/build-info.json');artifacts={cls:prefix+'/compiler/artifacts/'+cls+'.json' for cls in post['compiler_artifact_identity']['selected_artifacts']}
            need(plan['fuzz_source_freeze']['sha256']=='849fd34f3d7a8cefd1e6545395b0d65b8b6fe584cab10adf0a557f2ad161a8e7' and same(record['fuzz_provenance_before'],record['fuzz_provenance_after']) and same(record['fuzz_provenance_before'],plan['fuzz_source_freeze']['identity']),'native source freeze differs')
        if label=='native80k':
            for rel,item in plan['fuzz_source_freeze']['identity']['files'].items():need(digest(published[rel])==item['sha256'],'published property/excluded symbolic freeze differs')
        facts[label]=dict(compiler(store,doc,plan,actual['config-diagnostic'],artifacts,core,strict,baseline),executed_bodies=sum(len(v) for v in results.values()),original_wrapper_exit=wrapper)
        del doc,artifacts  # Release each full decoded BI before reading the next epoch.
    old_fail=store.j('epochs/failed69/result.json');need(integer(old_fail['exit_code'],2) and integer(old_fail['test_process_exit_code'],1) and old_fail['classification']=='inconclusive','old69 failure status changed')
    old_model=store.j('formal-history/typecheck-failed21d/result.json');need(digest(store.get('formal-history/typecheck-failed21d/project/keeper_scheduled_work_binding.qnt'))=='21d50cd9628a449c205351819206225a09a0c75971459e3423cc8bd2d21e2972' and integer(old_model['exit_code'],2) and len(old_model['phases'])==1 and integer(old_model['phases'][0]['exit_code'],1),'old failed model promoted')
    resource=store.j('formal-history/resource-stop83a/result.json');need(resource['phases']==[] and integer(resource['exit_code'],86) and resource['resource_abort'] is True,'old resource-stop promoted')
    need(published['specs/quint/solidity_lift/keeper_scheduled_work_binding.qnt']==store.get('formal-current/project/keeper_scheduled_work_binding.qnt'),'published model differs from measured V4 source')
    model=store.module('formal-current/runner.py',MODEL_SHA,'model');facts['model']=model_measurements(store,model)
    for arc in manifest['archives']:need(digest((root/arc['path']).read_bytes())==arc['sha256'],'archive changed during lazy verification')
    facts['scope']='review evidence only; no merge/deploy/adoption/campaign/formal proof';return facts

def main():
    ap=argparse.ArgumentParser(description=__doc__);ap.add_argument('--packet-root',type=pathlib.Path,default=pathlib.Path(__file__).parent);ap.add_argument('--manifest-sha256',required=True);args=ap.parse_args();print(json.dumps(verify(args.packet_root,args.manifest_sha256),sort_keys=True))
if __name__=='__main__':main()
