"""Independent current committed Git source validation epoch.
Original historical replay remains INCONCLUSIVE because its exact FIX.diff is missing.
Coverage profile: source/guard conservation preserved; all three test roots, minimum-IR diagnostic codegen, LCOV measurement and current Git epoch are explicit differences.
"""
import argparse, fcntl, hashlib, importlib.util, json, os, re, shutil, subprocess, sys, time, uuid
from pathlib import Path
SOURCE=Path('/Users/EBmic/membrane-solidity/.claude/worktrees/cs3-stage5-source-conservation')
OLD=Path('/private/tmp/carry-boundary-validation-prep-20261028-8489c14a48d544ffb22779f65b1b4e3d')
OLD_SHA='2819f8c913f39cc314ad8da42aef23c3d0daa0b2e3013005cfce4202387eb717'
MANIFEST_SHA='951e2d3d70efc32496f24c2122e4243af7a05fba9563d4b75e9f08f9034f6f33'
PIN_SHAS={'guard':'07915a155e307eb47fa796264f52ee8f35d490f156832fad150eeae293a37b89','helper':'68dd3b6f654615563dc3c9c113ca6354340766ef1caf9192898e88bc6cc7a9de','extra_adapter':'eb7971f84d780fb06690e137d500018d38a81dd6c05a4c120427ac0d5a03d9d5','forge':'f5457831a5740157932b8324cb8fd05390941ad23ef0db092acd074f1753bd07','solc':'81515b0e53deaa266d549545ccaac0a5a96e6d4e8201c77f673b2c710976d9ea'}
ROOTS={'test/KeeperScheduledWorkBindingMultiDemand.t.sol':'KeeperScheduledWorkBindingMultiDemandTest','test/KeeperScheduledWorkBindingProperties.t.sol':'KeeperScheduledWorkBindingProperties','test/KeeperScheduledWorkBinding.t.sol':'KeeperScheduledWorkBindingTest'}
MEMO='docs/CS3-KEEPER-SCHEDULED-WORK-BINDING.md'
CONFIGS=('foundry.toml','remappings.txt','foundry.lock')
PURE_ROOT=Path('/private/tmp/carry-ledger-gates-prep-20261028-45521556ba7c424b8a5f77b53a1e69c3/mutation')
PURE_PINS={'core':{'path':str(PURE_ROOT/'mutation_core.py'),'sha256':'aa1ee58a323e08c2e41b7946f79d973a0525188d932cae491268b5ecf20ead65'},'executor':{'path':str(PURE_ROOT/'run_one_mutant.py'),'sha256':'d5e7de734c82c8fd5f016e679aff94b28f8b432b0336253454884dcf1d985a6c'}}
SETTINGS_BASELINE=Path('/private/tmp/carry-boundary-validation-prep-20261028-8489c14a48d544ffb22779f65b1b4e3d/runs/native-candidate-e33a0fc880b8475f9998f5a2452cd304/project/out/build-info/b07c5b7d7ebbd9c3.json')
SETTINGS_BASELINE_SHA='1ffd2d7cd53ac9794af07d508185bce9cb7a14c218e31324ba79e85fab2b83ab'
def strict_helpers():
    core=loadpin(Path(PURE_PINS['core']['path']),PURE_PINS['core']['sha256'],'focused_strict_core')
    helper=loadpin(Path(PURE_PINS['executor']['path']),PURE_PINS['executor']['sha256'],'focused_strict_artifacts');helper.core=core
    return core,helper

def expected_compiler_settings(source_paths,config):
    # Reuse actual producer settings; only expand its observed uniform output template to this graph.
    regular(SETTINGS_BASELINE);need(sha(SETTINGS_BASELINE)==SETTINGS_BASELINE_SHA,'native66 compiler-settings baseline changed')
    need(SETTINGS_BASELINE.stat().st_size<=128*1024**2,'oversize baseline build-info')
    doc=json.loads(SETTINGS_BASELINE.read_bytes());settings=doc['input']['settings']
    need(set(settings)=={'remappings','optimizer','metadata','outputSelection','evmVersion','viaIR','libraries'},'unreviewed actual compiler settings keys')
    bridge={'remappings':config['remappings'],'optimizer':{'enabled':config['optimizer'],'runs':config['optimizer_runs']},'metadata':{'useLiteralContent':config['use_literal_content'],'bytecodeHash':config['bytecode_hash'],'appendCBOR':config['cbor_metadata']},'evmVersion':config['evm_version'],'viaIR':config['via_ir'],'libraries':{}}
    need(identical({k:v for k,v in settings.items() if k!='outputSelection'},bridge),'config-derived compiler/codegen baseline differs')
    selection=settings['outputSelection'];need(type(selection) is dict and selection,'missing baseline output template')
    template=next(iter(selection.values()));need(all(identical(v,template) for v in selection.values()),'nonuniform baseline output template')
    expected=dict(settings,outputSelection={rel:template for rel in sorted(source_paths)})
    return expected,[doc['solcVersion'],doc['solcLongVersion']]

def validate_configs(configs,pins,extra):
    _,strict=strict_helpers();default=extra.load(Path(pins['config-default']['path']));native=extra.load(Path(pins['config-native']['path']))
    strict.validate_effective_config(configs['config-default'],default);strict.validate_effective_config(configs['config-native'],native)
    strict.validate_effective_config(configs['config-diagnostic'],dict(native,extra_output=['storageLayout']))
    return extra.validate_config(configs['config-default'],configs['config-native'],configs['config-diagnostic'],default,native)

def validate_test_nodes(node,names):
    tests=[n for n in node['nodes'] if n.get('nodeType')=='FunctionDefinition' and n.get('name','').startswith('test')]
    need(identical(sorted(n['name'] for n in tests),sorted(names)),'compiled selected body test names differ')
    need(all(type(n.get('body')) is dict and n.get('implemented') is True and n.get('visibility') in ('public','external') for n in tests),'selected test body absent/not public')
    return [n['name'] for n in tests]

IMPLEMENTATION=Path('/private/tmp/carry-scheduled-work-binding-preparation-20261029-692409d097604c2ea17be16798c6e5f4/PARENT_FORMATTED_FIXTURE_V2.json')
IMPLEMENTATION_SHA='20da78563ced09cde97f285f6f05907146c963f0e103a39e39f715013f5303e1'
SELECTED_IMPLEMENTATION=Path('/private/tmp/carry-kswb-coverage-prep-20261030-f20dcaab/SELECTED_CURRENT.json')
SELECTED_IMPLEMENTATION_SHA='7f0f45369e7150bf0ca35aeb6b84d655af334d870ad52ec97839c8f7c0c04c39'
def selected_identity():
    regular(SELECTED_IMPLEMENTATION);need(sha(SELECTED_IMPLEMENTATION)==SELECTED_IMPLEMENTATION_SHA,'selected source manifest changed')
    d=json.loads(SELECTED_IMPLEMENTATION.read_bytes())
    need(d['selected_test']==next(iter(ROOTS)) and d['selected_contract']==next(iter(ROOTS.values())),'selected source/class differs')
    need(set(d['files'])=={d['selected_test'],MEMO} and type(d['test_count']) is int and d['test_count']==13 and len(d['tests'])==len(set(d['tests']))==13,'selected13 inventory/current memo differs')
    for rel,item in d['files'].items():
        f=SOURCE/rel;regular(f);need(f.stat().st_size==item['bytes'] and sha(f)==item['sha256'],'selected current source changed: '+rel)
    return d
CURRENT_GIT_EPOCH='current-committed-coverage-source-20261030'
CURRENT_GIT_HEAD='f20dcaabeac2291bd98378c9a30a8ba859dd2221'
CURRENT_GIT_BRANCH='feat/carry-scheduled-work-binding'
CURRENT_GIT_BINARY='/usr/bin/git'
CURRENT_GIT_IDENTITY=Path('/private/tmp/carry-kswb-coverage-prep-20261030-f20dcaab/CURRENT_GIT_SOURCE_IDENTITY.json')
CURRENT_GIT_IDENTITY_SHA='15516f8735fa6d8bdcb754d18f998002c24b50e17cddbceff745f8233a593a1c'

def author_identity():
    # New independent validation epoch; this does not repair historical provenance.
    regular(CURRENT_GIT_IDENTITY)
    need(sha(CURRENT_GIT_IDENTITY)==CURRENT_GIT_IDENTITY_SHA,'current Git manifest changed')
    d=json.loads(CURRENT_GIT_IDENTITY.read_bytes())
    need(d['format']==1 and d['epoch']==CURRENT_GIT_EPOCH,'wrong current-source epoch')
    need(d['head']==CURRENT_GIT_HEAD and d['branch']==CURRENT_GIT_BRANCH,'wrong reviewed current Git identity')
    def safe_rel(rel):
        need(type(rel) is str and rel and '\\' not in rel and not Path(rel).is_absolute() and all(x not in ('','.','..','.git') for x in rel.split('/')),'unsafe current source path')
    def no_symlink_path(p):
        for q in (p,*p.parents):need(not q.is_symlink(),'symlink in current identity path: '+str(q))
    git_path=Path(d['git']['physical_path']);no_symlink_path(git_path);regular(git_path)
    need(str(git_path)==CURRENT_GIT_BINARY and str(git_path.resolve())==str(git_path),'wrong physical Git executable')
    need(git_path.stat().st_size==d['git']['bytes'] and sha(git_path)==d['git']['sha256'],'Git executable changed')
    routing=d['git_routing'];no_symlink_path(SOURCE)
    dotgit=SOURCE/'.git';no_symlink_path(dotgit);regular(dotgit)
    need(str(dotgit)==routing['dotgit']['path'] and dotgit.stat().st_size==routing['dotgit']['bytes'] and sha(dotgit)==routing['dotgit']['sha256'],'worktree .git identity changed')
    dottext=dotgit.read_text().strip()
    need(dottext.startswith('gitdir: ') and len(dottext.splitlines())==1,'invalid worktree .git pointer')
    git_dir=Path(dottext[len('gitdir: '):]);need(git_dir.is_absolute() and str(git_dir)==routing['git_dir'],'worktree Git directory changed')
    no_symlink_path(git_dir);need(git_dir.is_dir() and str(git_dir.resolve())==str(git_dir),'nonphysical worktree Git directory')
    commonfile=git_dir/'commondir';no_symlink_path(commonfile);regular(commonfile)
    need(str(commonfile)==routing['commondir_file']['path'] and commonfile.stat().st_size==routing['commondir_file']['bytes'] and sha(commonfile)==routing['commondir_file']['sha256'],'Git commondir pointer changed')
    commontext=commonfile.read_text().strip();need(commontext and len(commontext.splitlines())==1,'invalid Git commondir pointer')
    common_dir=git_dir/commontext;no_symlink_path(common_dir);common_dir=common_dir.resolve()
    need(str(common_dir)==routing['common_dir'] and common_dir.is_dir(),'Git common directory changed')
    git_env={k:v for k,v in os.environ.items() if not k.upper().startswith('GIT_')}
    git_env.update(GIT_CONFIG_NOSYSTEM='1',GIT_CONFIG_GLOBAL='/dev/null')
    def git(*args):
        return subprocess.check_output([str(git_path),'--no-replace-objects','-C',str(SOURCE),*args],env=git_env)
    def check_head():
        need(git('rev-parse','--show-toplevel').decode().strip()==routing['top_level']==str(SOURCE),'Git top level changed')
        need(git('rev-parse','--absolute-git-dir').decode().strip()==str(git_dir),'Git worktree route changed')
        need(git('rev-parse','--path-format=absolute','--git-common-dir').decode().strip()==str(common_dir),'Git common route changed')
        need(sha(dotgit)==routing['dotgit']['sha256'] and sha(commonfile)==routing['commondir_file']['sha256'],'Git routing metadata changed during authentication')
        need(git('rev-parse','--verify','HEAD^{commit}').decode().strip()==CURRENT_GIT_HEAD,'current HEAD changed')
        need(git('branch','--show-current').decode().strip()==CURRENT_GIT_BRANCH,'current branch changed')
    no_symlink_path(SOURCE);check_head()
    need(git('rev-parse','--show-object-format').decode().strip()==d['git']['object_format']=='sha1','Git object format changed')
    required=set(d['compiled_project_files'])|set(d['old_author_leaf_paths'])|set(selected_identity()['files'])
    need(set(d['files'])==required and set(d['compiled_project_files'])==set(d['files']),'current Git manifest scope differs')
    current_files={}
    for rel,item in d['files'].items():
        safe_rel(rel);need(not rel.startswith('lib/'),'library identity belongs to unchanged namespace guards')
        p=SOURCE/rel;no_symlink_path(p);regular(p);raw=p.read_bytes()
        need(len(raw)==item['bytes'] and hashlib.sha256(raw).hexdigest()==item['sha256'],'current Git source changed: '+rel)
        rows=git('ls-tree','-z',CURRENT_GIT_HEAD,'--',rel).split(b'\0')
        need(len(rows)==2 and rows[-1]==b'','ambiguous Git tree entry: '+rel)
        header,actual=rows[0].split(b'\t');mode,kind,oid=header.decode().split()
        need(actual.decode()==rel and mode==item['git_mode']=='100644' and kind=='blob' and oid==item['git_blob_oid'],'Git tree identity changed: '+rel)
        blob=git('cat-file','blob',oid)
        need(blob==raw and hashlib.sha1(b'blob '+str(len(raw)).encode()+b'\0'+raw).hexdigest()==oid,'Git blob differs from actual source: '+rel)
        current_files[rel]={'origin':str(p),'bytes':len(raw),'sha256':item['sha256']}
    selected=selected_identity()
    need(d['selected_identity_sha256']==SELECTED_IMPLEMENTATION_SHA and identical(d['new_test_names'],selected['tests']),'selected13 identity differs from current Git manifest')
    for rel,item in selected['files'].items():
        need(current_files[rel]['bytes']==item['bytes'] and current_files[rel]['sha256']==item['sha256'],'selected source disagrees with current Git identity: '+rel)
    check_head();need(sha(git_path)==d['git']['sha256'],'Git executable changed during identity check')
    return {'mode':CURRENT_GIT_EPOCH,'manifest_sha256':CURRENT_GIT_IDENTITY_SHA,'branch':CURRENT_GIT_BRANCH,'current_head':CURRENT_GIT_HEAD,'files':current_files,'selected_manifest_sha256':SELECTED_IMPLEMENTATION_SHA,'new_test_names':selected['tests'],'library_identity':'unchanged exact1231 namespace/origin and actual-source overlap checks','historical_replay':'INCONCLUSIVE: missing original FIX.diff; no historical equivalence claimed'}

def need(ok,msg):
    if not ok: raise ValueError(msg)
def sha(p):
    h=hashlib.sha256()
    with Path(p).open('rb') as f:
        for b in iter(lambda:f.read(65536),b''):h.update(b)
    return h.hexdigest()
def encode(x):return json.dumps(x,sort_keys=True,separators=(',',':'),allow_nan=False).encode()
def identical(a,b):return encode(a)==encode(b)
def zero_code(value):return type(value) is int and value==0
def regular(p):
    need(p.is_file() and not any(q.is_symlink() for q in (p,*p.parents)), 'missing/nonphysical input: '+str(p))
def loadpin(path,digest,name):
    regular(path);need(sha(path)==digest,'pin changed: '+name)
    sys.dont_write_bytecode=True
    spec=importlib.util.spec_from_file_location(name,path);m=importlib.util.module_from_spec(spec);spec.loader.exec_module(m);return m

def dependencies():
    manifest=OLD/'INPUT_MANIFEST.json';regular(manifest);need(sha(manifest)==MANIFEST_SHA,'historical tool mapping changed')
    pins=json.loads(manifest.read_bytes())['pins']
    for key,item in pins.items():
        regular(Path(item['path']));need(sha(item['path'])==item['sha256'],'tool/evidence pin changed: '+key)
    for key,value in PIN_SHAS.items():need(pins[key]['sha256']==value,'wrong tool identity: '+key)
    for item in PURE_PINS.values():regular(Path(item['path']));need(sha(item['path'])==item['sha256'],'pure helper identity changed')
    regular(SETTINGS_BASELINE);need(sha(SETTINGS_BASELINE)==SETTINGS_BASELINE_SHA,'actual settings baseline identity changed')
    old=loadpin(OLD/'run_successor_validation.py',OLD_SHA,'focused_existing_parser')
    return pins,old

def library_support():
    path=OLD/'INPUT_MANIFEST.json';regular(path);need(sha(path)==MANIFEST_SHA,'library namespace manifest changed')
    historical=json.loads(path.read_bytes())['variants']['candidate']
    support={rel:{k:item[k] for k in ('origin','bytes','sha256')} for rel,item in historical.items() if rel.startswith('lib/')}
    need(len(support)==1231,'exact1231 physical library namespace required')
    objects=Path('/private/tmp/carry-l6-replay-restore-20261028-d12e7e05b16645c9a9e88c4e1778215e/objects')
    for rel,item in support.items():
        need(not Path(rel).is_absolute() and '..' not in Path(rel).parts and '.git' not in Path(rel).parts,'unsafe namespace member')
        origin=Path(item['origin']);need(origin.parent==objects and origin.name==item['sha256'],'library origin not exact pinned object')
        regular(origin);need(origin.stat().st_size==item['bytes'] and sha(origin)==item['sha256'],'immutable library object changed: '+rel)
    return support

def merge_library_support(files,compiler_sources,support):
    need(set(compiler_sources)<=set(files),'compiled sources absent from closure')
    merged=dict(files)
    for rel,item in support.items():
        need(rel.startswith('lib/') and not Path(rel).is_absolute() and '..' not in Path(rel).parts,'unsafe library support path')
        if rel in merged:
            need(identical({k:merged[rel][k] for k in ('bytes','sha256')},{k:item[k] for k in ('bytes','sha256')}),'library overlap hash/bytes conflict: '+rel)
        else:merged[rel]=item
    return merged,list(compiler_sources)

def plan(guard):
    # Only explicit local remappings are accepted; no network or package discovery.
    author=author_identity()
    mappings=[]
    for line in (SOURCE/'remappings.txt').read_text().splitlines():
        line=line.strip()
        if not line or line.startswith('#'):continue
        a,b=line.split('=',1);need(':' not in a and a and b,'contextual/invalid remapping unsupported');mappings.append((a,b))
    mappings.sort(key=lambda x:-len(x[0]))
    pending=list(ROOTS);files={};edges=[];expected={}
    while pending:
        rel=pending.pop()
        if rel in files:continue
        p=SOURCE/rel;regular(p);need(p.resolve().is_relative_to(SOURCE.resolve()),'escaped source root')
        raw=p.read_bytes();need(len(raw)<=8*1024**2,'oversize source')
        files[rel]={'origin':str(p),'bytes':len(raw),'sha256':hashlib.sha256(raw).hexdigest()}
        for imp in guard.imports(raw.decode()):
            if imp.startswith('.'):
                resolved=os.path.normpath(str(Path(rel).parent/imp))
            else:
                matches=[(a,b) for a,b in mappings if imp.startswith(a)]
                resolved=os.path.normpath(matches[0][1]+imp[len(matches[0][0]):]) if matches else os.path.normpath(imp)
            need(not Path(resolved).is_absolute() and '..' not in Path(resolved).parts and resolved.endswith('.sol'),'unsafe/unresolved import')
            edges.append({'importer':rel,'import':imp,'resolved':resolved});pending.append(resolved)
    compiler_sources=sorted(files)
    support=library_support()
    files,compiler_sources=merge_library_support(files,compiler_sources,support)
    for rel in (*CONFIGS,MEMO):
        p=SOURCE/rel;regular(p);files[rel]={'origin':str(p),'bytes':p.stat().st_size,'sha256':sha(p)}
    validate_author_scope(author,files)
    for rel,suite in ROOTS.items():
        source=guard.strip_comments((SOURCE/rel).read_text())
        need(re.search(r'\bcontract\s+'+suite+r'\b',source),'expected concrete root class absent: '+suite)
        names=re.findall(r'\bfunction\s+(test\w+)\s*\(',source)
        need(names and len(names)==len(set(names)),'ambiguous test inventory: '+suite)
        expected[suite]=names
    need(identical(expected['KeeperScheduledWorkBindingMultiDemandTest'],author['new_test_names']),'new test names differ from frozen author inventory')
    need('contracts/lib/KeeperScheduledWorkBinding.sol' in files and 'test/helpers/KeeperScheduledWorkExecutionHarness.sol' in files,'new library/helper absent from real closure')
    return {'format':3,'compiler_sources':compiler_sources,'library_namespace':{'manifest_path':str(OLD/'INPUT_MANIFEST.json'),'manifest_sha256':MANIFEST_SHA,'objects':support},'proof_pins':PURE_PINS,'settings_baseline':{'path':str(SETTINGS_BASELINE),'sha256':SETTINGS_BASELINE_SHA},'author_identity':author,'source_root':str(SOURCE),'root_contracts':ROOTS,'expected_suite_tests':expected,'files':dict(sorted(files.items())),'import_edges':sorted(edges,key=lambda x:(x['importer'],x['import'])),'runner_sha256':sha(__file__),'commands':{'native_baseline':build_native_command(dependencies()[0],Path('/$OWNED_RUN/project')),'coverage':build_test_command(dependencies()[0],Path('/$OWNED_RUN/project'))},'policy':{'coverage':'offline-j1-ir-minimum-fixedseed0x5c3-256','dynamic_test_linking':False,'diagnostic_output':'build-info/AST/storageLayout','closure':'exact recursive imports only; source bodies copied unchanged','source_freeze':'parent-reviewed complete plan hash required'}}

def validate_author_scope(author,files):
    need(set(author['files'])=={rel for rel in files if not rel.startswith('lib/')},'Git identity must exactly cover every non-library closure/config/memo leaf')


def verify_plan(p,guard):
    now=plan(guard);need(identical(now,p),'source/closure/test inventory changed since frozen plan')
    return {k:v['sha256'] for k,v in p['files'].items()}

def validate_coverage_settings(actual,settings):
    codegen_keys={'optimizer','viaIR','outputSelection'}
    need(identical({k:v for k,v in actual.items() if k not in codegen_keys},{k:v for k,v in settings.items() if k not in codegen_keys}),'coverage changed non-codegen settings')
    need(actual.get('viaIR') is True,'coverage minimum-IR flag not reflected')
    need(type(actual.get('optimizer')) is dict and actual['optimizer']!=settings['optimizer'],'coverage optimizer diagnostic not distinct from ordinary native')

def verify_outputs(project,p,config,coverage=True,outdir=None):
    outdir=outdir or project/'out'
    core,strict=strict_helpers();sol=set(p['compiler_sources']);need(len(sol)==len(p['compiler_sources']) and sol<=set(p['files']),'invalid explicit compiler graph')
    need(len(sol)==len(p['compiler_sources']),'exact frozen coverage graph differs')
    infos=sorted((outdir/'build-info').glob('*.json'));need(len(infos)==1,'exactly one full build-info required')
    path=infos[0];regular(path);need(path.stat().st_size<=128*1024**2,'oversize build-info');doc=json.loads(path.read_bytes())
    settings,compiler=expected_compiler_settings(sol,config)
    actual=doc['input']['settings']
    if coverage:
        validate_coverage_settings(actual,settings)
        # Exact minimum-IR optimizer/output selection remains parent-review-pending.
        proof=core.source_proof(doc,{rel:p['files'][rel]['sha256'] for rel in sol},actual,compiler)
    else:
        proof=core.source_proof(doc,{rel:p['files'][rel]['sha256'] for rel in sol},settings,compiler)
    asts={}
    for rel in sol:
        ast=doc['output']['sources'][rel]['ast'];need(type(ast) is dict and ast.get('absolutePath')==rel,'AST object/path mismatch');asts[rel]=ast
        need(doc['input']['sources'][rel]['content'].encode()==(project/rel).read_bytes(),'compiler input/copy bytes differ')
    artifacts={};targets=dict(ROOTS)
    targets.update({'contracts/lib/KeeperScheduledWorkBinding.sol':'KeeperScheduledWorkBinding',
      'contracts/vaults/ScheduledOneShot4626.sol':'ScheduledOneShot4626',
      'contracts/vaults/ScheduledOneShot4626Factory.sol':'ScheduledOneShot4626Factory',
      'contracts/vaults/AsyncExitLedger.sol':'AsyncExitLedger',
      'contracts/vaults/KeeperWorkRootLedger.sol':'KeeperWorkRootLedger'})
    for rel,suite in targets.items():
        nodes=[n for n in asts[rel]['nodes'] if n.get('nodeType')=='ContractDefinition' and n.get('name')==suite]
        need(len(nodes)==1 and nodes[0].get('abstract') is False,'selected AST contract missing/abstract')
        names=validate_test_nodes(nodes[0],p['expected_suite_tests'][suite]) if suite in p['expected_suite_tests'] else []
        ap=outdir/Path(rel).name/(suite+'.json');regular(ap);need(ap.stat().st_size<=16*1024**2,'oversize selected artifact')
        artifact=json.loads(ap.read_bytes());compiled=doc['output']['contracts'][rel][suite]
        need(type(artifact.get('abi')) is list and type(compiled.get('abi')) is list and type(artifact.get('storageLayout')) is dict,'ABI/layout field shape malformed')
        need('storageLayout' not in compiled or type(compiled['storageLayout']) is dict,'compiled layout field malformed')
        empty=strict.compiler_ast_has_empty_declared_layout(doc,rel,suite)
        strict.artifact_matches_contract(artifact,compiled,empty_declared_layout=empty)
        need(artifact['bytecode']['object'].removeprefix('0x'),'selected deployable artifact absent')
        metadata=json.loads(artifact['rawMetadata']);need(identical(metadata['settings']['compilationTarget'],{rel:suite}),'selected artifact identity mismatch')
        artifacts[suite]={'path':str(ap),'sha256':sha(ap),'test_names':names,'empty_declared_layout_proven':empty,'scope':'fresh compile identity; no installed runtime claim'}
    return {'compiler_input_proof':proof,'ordinary_native_settings':settings,'actual_coverage_settings':actual,'settings_scope':('minimum-IR diagnostic; exact optimizer/output selection pending independent review; no ordinary-native equivalence' if coverage else 'ordinary native optimizer; exact pinned baseline settings'),'build_info':{'path':str(path),'sha256':sha(path),'bytes':path.stat().st_size},'selected_artifacts':artifacts}


def build_native_command(pins,project):
    selector='^('+'|'.join(re.escape(x) for x in ROOTS.values())+')$'
    return [pins['forge']['path'],'test','--root',str(project),'--use',pins['solc']['path'],'--offline','-j','1','--fuzz-seed','0x5c3','--fuzz-runs','256','--match-contract',selector,'--match-path','test/KeeperScheduledWorkBinding*.t.sol','-vv','--out',str(project.parent/'native-out'),'--cache-path',str(project.parent/'native-cache'),'--build-info-path',str(project.parent/'native-out/build-info'),'--build-info','--ast','--extra-output','storageLayout']

def build_test_command(pins,project):
    selector='^('+'|'.join(re.escape(x) for x in ROOTS.values())+')$'
    return [pins['forge']['path'],'coverage','--root',str(project),'--use',pins['solc']['path'],'--offline','-j','1','--fuzz-seed','0x5c3','--fuzz-runs','256','--match-contract',selector,'--match-path','test/KeeperScheduledWorkBinding*.t.sol','--ir-minimum','--report','summary','--report','lcov','--report-file',str(project/'out/coverage.lcov'),'--no-match-coverage','^(test/|script/|lib/)','-vv','--build-info','--ast','--extra-output','storageLayout']

def forbidden_environment_keys(environ):
    prefixes=('FOUNDRY_','DAPP_','SVM_','HALMOS_','PYTHON','DYLD_','LD_')
    exact={'SOLC_VERSION','SOLC_BINARY','SVM_HOME','XDG_DATA_HOME','RAYON_NUM_THREADS','Z3_LIBRARY_PATH'}
    return sorted(k for k in environ if k.upper().startswith(prefixes) or k.upper() in exact)


def validate_environment(environ):
    need(not forbidden_environment_keys(environ),'inherited tool/Python/loader environment override refused')
    need(environ.get('HOME')=='/Users/EBmic','unexpected HOME')


def snapshot_native_outputs(run):
    result={}
    for name in ('native-out','native-cache'):
        root=run/name
        need(root.is_dir() and not root.is_symlink(),'native output/cache root absent or symlink')
        for path in sorted(root.rglob('*')):
            need(not path.is_symlink(),'native output/cache symlink')
            if path.is_dir():continue
            regular(path)
            st=path.stat();need(st.st_nlink==1,'native output/cache hardlink')
            result[str(path.relative_to(run))]={'bytes':st.st_size,'sha256':sha(path)}
    need(result,'empty native output/cache snapshot')
    return result


def verify_native_outputs(run,expected):
    actual=snapshot_native_outputs(run)
    need(identical(actual,expected),'native artifacts/cache changed after baseline')
    return actual


def execute(p,pins,old,guard,helper,extra,materialize_only):
    started=time.monotonic();run=Path('/private/tmp')/('carry-kswb-coverage-validation-'+uuid.uuid4().hex);run.mkdir();project=run/'project'
    report={'phases':[],'classification':'inconclusive','resource_abort':False,'timed_out':False,'deadline_seconds':600,'runner_sha256':sha(__file__),'plan_sha256':hashlib.sha256(encode(p)).hexdigest(),'expected_suite_tests':p['expected_suite_tests']}
    guard.snapshot=helper.SampledDeadline(guard.snapshot,started);cancellation=guard.CancellationGuard(report);code=2;expected=None;native_snapshot=None
    with guard.GLOBAL_LOCK.open('a') as lock,cancellation:
        try:
            cancellation.install();helper.install_interrupt(cancellation);fcntl.flock(lock.fileno(),fcntl.LOCK_EX|fcntl.LOCK_NB)
            validate_environment(os.environ)
            guard.snapshot(report,prelaunch=True)
            expected=verify_plan(p,guard);report['origins_before_sha256']=expected
            report['library_objects_before_sha256']={rel:item['sha256'] for rel,item in library_support().items()}
            needed=sum(x['bytes'] for x in p['files'].values());need(shutil.disk_usage(guard.DATA).free-needed>=guard.DISK_FLOOR+512*1024**2,'disk materialization/output headroom insufficient')
            project.mkdir()
            for i,(rel,item) in enumerate(p['files'].items()):
                cancellation.check()
                if i%16==0:guard.snapshot(report,prelaunch=True)
                dst=project/rel;dst.parent.mkdir(parents=True,exist_ok=True)
                with Path(item['origin']).open('rb') as src,dst.open('xb') as out:shutil.copyfileobj(src,out)
            report['copied_sha256']=guard.inspect(project,expected,True);report['origins_after_copy_sha256']=verify_plan(p,guard)
            if materialize_only:report['classification']='materialized-only-no-native-execution';code=0
            else:
                env=dict(os.environ);native=dict(env,FOUNDRY_DYNAMIC_TEST_LINKING='false');configs={}
                for label,environ,options in [('config-default',env,[]),('config-native',native,[]),('config-diagnostic',native,['--extra-output','storageLayout'])]:
                    need(zero_code(guard.execute([pins['forge']['path'],'config','--json',*options],project,environ,run,label,report,cancellation)),'config query failed/noninteger outcome')
                    configs[label]=extra.load(run/(label+'.stdout'))
                report['config_deltas']=validate_configs(configs,pins,extra)
                report['native_baseline_command']=build_native_command(pins,project)
                result=guard.execute(report['native_baseline_command'],project,native,run,'native-baseline',report,cancellation)
                need(zero_code(result),'ordinary native baseline failed')
                baseline_counters=guard.scan_log_paths([run/'native-baseline.stdout',run/'native-baseline.stderr'])
                need(baseline_counters['log_parse_complete'] and not baseline_counters['fail_lines'] and not baseline_counters['skip_lines'],'ordinary baseline nonpositive/incomplete raw outcomes')
                report['native_baseline_results']=old.parse_selected(run/'native-baseline.stdout',p['expected_suite_tests'])
                report['native_baseline_compiled_identity']=verify_outputs(project,p,configs['config-diagnostic'],coverage=False,outdir=run/'native-out')
                native_snapshot=snapshot_native_outputs(run);report['native_outputs_before_coverage']=native_snapshot
                report['command']=build_test_command(pins,project)
                report['environment_delta']={'FOUNDRY_DYNAMIC_TEST_LINKING':'false'}
                guard.write_json(run/'launch.json',report)
                result=guard.execute(report['command'],project,native,run,'forge-test',report,cancellation);report['test_process_exit_code']=result
                report['native_outputs_after_coverage']=verify_native_outputs(run,native_snapshot)
                need(zero_code(result),'test process failed/noninteger outcome; inconclusive')
                report['log_counters']=guard.scan_log_paths([run/'forge-test.stdout',run/'forge-test.stderr'])
                need(report['log_counters']['log_parse_complete'] and not report['log_counters']['fail_lines'] and not report['log_counters']['skip_lines'],'nonpositive/incomplete raw outcomes')
                report['selected_results']=old.parse_selected(run/'forge-test.stdout',p['expected_suite_tests']);report['compiled_identity']=verify_outputs(project,p,configs['config-diagnostic']);report['coverage']=parse_lcov(project/'out/coverage.lcov',project,p)
                report['classification']='coverage-diagnostic-source-verified-parent-settings-and-gap-review-required';code=0
            guard.snapshot(report,prelaunch=True);cancellation.check()
        except guard.Cancelled as exc:
            cancellation.defer();code=128+exc.signum;report.update(classification='inconclusive',error=str(exc))
        except BaseException as exc:
            code=124 if isinstance(exc,helper.SymbolicTimeout) else (86 if isinstance(exc,guard.ResourceAbort) else 2)
            report.update(classification='inconclusive',error=type(exc).__name__+': '+str(exc),timed_out=isinstance(exc,helper.SymbolicTimeout),resource_abort=isinstance(exc,guard.ResourceAbort))
        finally:
            if native_snapshot is not None:
                try:report['native_outputs_final']=verify_native_outputs(run,native_snapshot)
                except BaseException as exc:report.update(native_output_identity_error=str(exc),classification='inconclusive');code=2
            try:
                report['origins_after_sha256']=verify_plan(p,guard)
                report['library_objects_after_sha256']={rel:item['sha256'] for rel,item in library_support().items()}
                if expected is not None and project.exists():report['copied_after_sha256']=guard.inspect(project,expected,True)
                dependencies()
            except BaseException as exc:report.update(identity_error=str(exc),classification='inconclusive');code=2
            if any(not zero_code(phase.get('exit_code')) for phase in report['phases']):report.update(classification='inconclusive',phase_code_error='nonzero/noninteger phase exit');code=2
            groups=[]
            for phase in report['phases']:
                if phase.get('started'):
                    try:os.killpg(phase['process_group'],0)
                    except ProcessLookupError:continue
                    except OSError:pass
                    groups.append(phase['process_group'])
            report['owned_groups_confirmed_gone']=not groups
            pending=cancellation.pending if groups else cancellation.seal()
            if groups or pending is not None:
                code=128+pending if pending is not None else 2;report.update(classification='inconclusive',cleanup_unresolved_groups=groups)
            report.update(exit_code=code,elapsed_seconds=time.monotonic()-started,terminal_cancellation_cutoff_sealed=cancellation.sealed,cancellation_signal_count=cancellation.received_count,cancellation_signals=list(cancellation.received))
            guard.write_json(run/'result.json',report)
    print(json.dumps({'result':str(run/'result.json'),'exit_code':code}));return code

def parse_lcov(path,project,p):
    regular(path);need(path.stat().st_size<=16*1024**2,'coverage report too large')
    target='contracts/lib/KeeperScheduledWorkBinding.sol';copied=project/target;regular(copied)
    raw=copied.read_bytes();frozen=p['files'][target]
    need(len(raw)==frozen['bytes'] and hashlib.sha256(raw).hexdigest()==frozen['sha256'],'LCOV copied source differs from frozen identity')
    line_count=len(raw.splitlines());allowed={target,str(copied)};records=[];current=None
    def number(value):
        need(re.fullmatch(r'[0-9]+',value) is not None,'LCOV integer is not unsigned decimal')
        return int(value)
    for line in path.read_text().splitlines():
        if line.startswith('SF:'):
            need(current is None,'nested LCOV record');current={'source':line[3:],'lines':{},'branches':{},'totals':{}}
        elif line=='end_of_record':
            need(current is not None,'LCOV end without source');records.append(current);current=None
        elif line.startswith('DA:'):
            need(current is not None,'DA without source');a=line[3:].split(',');need(len(a) in (2,3),'invalid DA arity');n=number(a[0]);hits=number(a[1]);need(n>0 and n not in current['lines'],'invalid/duplicate DA');current['lines'][n]=hits
        elif line.split(':',1)[0] in ('LF','LH','BRF','BRH'):
            need(current is not None,'total without source');key,value=line.split(':',1);need(key not in current['totals'],'duplicate total');current['totals'][key]=number(value)
        elif line.startswith('BRDA:'):
            need(current is not None,'BRDA without source');a=line[5:].split(',');need(len(a)==4,'invalid BRDA');key=tuple(number(v) for v in a[:3]);hits=0 if a[3]=='-' else number(a[3]);need(key[0]>0 and key not in current['branches'],'invalid/duplicate branch');current['branches'][key]=hits
    need(current is None,'unterminated LCOV record')
    matches=[r for r in records if r['source'] in allowed]
    need(len(matches)==1,'exactly one exact copied-target LCOV record required');r=matches[0];need(r['lines'] and r['branches'],'nonempty target line and branch data required')
    need(all(n<=line_count for n in r['lines']) and all(k[0]<=line_count for k in r['branches']),'LCOV line outside frozen copied source')
    totals={'LF':len(r['lines']),'LH':sum(x>0 for x in r['lines'].values()),'BRF':len(r['branches']),'BRH':sum(x>0 for x in r['branches'].values())}
    need(r['totals']==totals,'LCOV declared line/branch totals differ from entries')
    return {'path':str(path),'sha256':sha(path),'source':r['source'],'source_sha256':frozen['sha256'],'source_line_count':line_count,'line_total':len(r['lines']),'line_hit':totals['LH'],'branch_total':len(r['branches']),'branch_hit':totals['BRH'],'uncovered_lines':[n for n,v in r['lines'].items() if not v],'uncovered_branches':[','.join(map(str,n)) for n,v in r['branches'].items() if not v],'scope':'measurement only; every library gap needs source/test/defensive reachability review before any 100-percent gate claim'}

def main():
    validate_environment(os.environ)
    need(sys.flags.isolated==1 and sys.flags.no_site==1 and sys.dont_write_bytecode,'launch interpreter with -I -S -B')
    ap=argparse.ArgumentParser(description=__doc__);group=ap.add_mutually_exclusive_group();group.add_argument('--materialize',action='store_true');group.add_argument('--execute',action='store_true')
    ap.add_argument('--frozen-plan',type=Path);ap.add_argument('--frozen-plan-sha256');args=ap.parse_args()
    pins,old=dependencies();guard=loadpin(Path(pins['guard']['path']),PIN_SHAS['guard'],'focused_guard')
    try:p=plan(guard)
    except (OSError,ValueError) as exc:print(json.dumps({'status':'preparation-blocked','reason':str(exc)}));return 2
    if not (args.execute or args.materialize):
        print(json.dumps({'status':'preparation-only-source-not-frozen','plan_sha256':hashlib.sha256(encode(p)).hexdigest(),'plan':p},sort_keys=True));return 0
    need(args.frozen_plan is not None and re.fullmatch('[0-9a-f]{64}',args.frozen_plan_sha256 or ''),'explicit parent-reviewed frozen plan and SHA required')
    regular(args.frozen_plan);need(args.frozen_plan.stat().st_size<=8*1024**2,'oversize frozen plan');need(sha(args.frozen_plan)==args.frozen_plan_sha256,'frozen plan hash mismatch')
    frozen=json.loads(args.frozen_plan.read_bytes());need(identical(frozen,p),'frozen source plan differs')
    helper=loadpin(Path(pins['helper']['path']),PIN_SHAS['helper'],'focused_deadline');extra=loadpin(Path(pins['extra_adapter']['path']),PIN_SHAS['extra_adapter'],'focused_config')
    return execute(frozen,pins,old,guard,helper,extra,args.materialize)
if __name__=='__main__':sys.exit(main())
