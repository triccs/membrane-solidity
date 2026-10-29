"""Portable negative controls. Uses packaged exact pure predicates, never compiler/prover jobs."""
import argparse,copy,gzip,hashlib,importlib.util,io,json,pathlib,sys,tarfile,tempfile,unittest
ap=argparse.ArgumentParser();ap.add_argument('--packet-root',type=pathlib.Path,default=pathlib.Path(__file__).parent);ap.add_argument('--manifest-sha256',required=True);args,rest=ap.parse_known_args();sys.argv=[sys.argv[0]]+rest
source=pathlib.Path(__file__).with_name('verify_packet.py')
if not source.exists():source=pathlib.Path(__file__).with_name('verify_binding_review_packet.py')
spec=importlib.util.spec_from_file_location('portable_checker_under_test',source);V=importlib.util.module_from_spec(spec);spec.loader.exec_module(V)
def pair():
    c={'abi':[{'type':'event','name':'E','anonymous':False,'inputs':[]}],'storageLayout':{'storage':[{'offset':0}],'types':{}},'metadata':'{"a":1}','evm':{'bytecode':{'object':'abc','linkReferences':{}},'deployedBytecode':{'object':'def','linkReferences':{},'immutableReferences':{}}}}
    a={'abi':copy.deepcopy(c['abi']),'storageLayout':copy.deepcopy(c['storageLayout']),'rawMetadata':c['metadata'],'bytecode':copy.deepcopy(c['evm']['bytecode']),'deployedBytecode':copy.deepcopy(c['evm']['deployedBytecode'])};return a,c
class PortableControls(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        raw=(args.packet_root/'MANIFEST.json').read_bytes();V.need(V.digest(raw)==args.manifest_sha256,'control fixture manifest pin differs');m=V.json_bytes(raw);data=V.ArchiveData()
        for a in m['archives']:data.merge(V.read_archive(args.packet_root/a['path'],a['sha256'],a['members']))
        cls.store=V.Store(data);cls.core=cls.store.module('strict-proof/mutation_core.py',V.CORE_SHA,'core_controls');cls.strict=cls.store.module('strict-proof/run_one_mutant.py',V.EXEC_SHA,'executor_controls');cls.strict.core=cls.core
        cls.parser=cls.store.module('verifier-dependencies/selected-results-parser.py',V.PARSER_SHA,'parser_controls');cls.model=cls.store.module('formal-current/runner.py',V.MODEL_SHA,'model_controls');cls.model.read_json=lambda p:cls.model.strict_json(p.read_text())
    def archive(self,entries,rows,mutation=None):
        with tempfile.TemporaryDirectory() as folder:
            p=pathlib.Path(folder).resolve(strict=True)/'test.tar.gz'
            with p.open('wb') as raw:
                with gzip.GzipFile(filename='',fileobj=raw,mode='wb',mtime=0) as gz:
                    with tarfile.open(fileobj=gz,mode='w|',format=tarfile.PAX_FORMAT) as t:
                        for name,value in entries:
                            info=tarfile.TarInfo(name);info.size=len(value);info.mode=0o644;info.uid=info.gid=info.mtime=0;info.uname=info.gname=''
                            if mutation:mutation(info)
                            t.addfile(info,io.BytesIO(value))
            return V.read_archive(p,V.digest(p.read_bytes()),rows)
    def test_valid_regular_unique_archive(self):
        rows=[{'member':'raw.json','bytes':2,'sha256':V.digest(b'{}')}];self.assertEqual(self.archive([('raw.json',b'{}')],rows),{'raw.json':b'{}'})
    def test_corrupt_member_content_rejected_even_with_correct_outer_hash(self):
        with self.assertRaisesRegex(ValueError,r'^member bytes/hash differ$'):self.archive([('raw.json',b'[]')],[{'member':'raw.json','bytes':2,'sha256':V.digest(b'{}')}])
    def test_duplicate_member_rejected(self):
        with self.assertRaisesRegex(ValueError,r'^unexpected/duplicate tar member$'):self.archive([('raw.json',b'{}'),('raw.json',b'{}')],[{'member':'raw.json','bytes':2,'sha256':V.digest(b'{}')}])
    def test_missing_raw_member_rejected(self):
        with self.assertRaisesRegex(ValueError,r'^missing/unsorted members$'):self.archive([], [{'member':'raw.json','bytes':2,'sha256':V.digest(b'{}')}])
        with self.assertRaisesRegex(ValueError,r'^missing raw evidence: missing-stdout$'):V.Store({}).get('missing-stdout')
    def test_failed_native_outcome_not_positive(self):
        text='Ran 1 test for test/X.t.sol:Suite\n[FAIL: reason] test_A() (gas: 1)\nSuite result: FAILED. 0 passed; 1 failed; 0 skipped\n'
        with self.assertRaises(ValueError):self.parser.parse_selected(V.Text(text.encode()),{'Suite':['test_A']})
    def test_optimizer_bool_integer_and_ast_null_rejected(self):
        settings={'optimizer':{'enabled':True,'runs':200}};doc={'solcVersion':'0.8.28','solcLongVersion':'0.8.28','input':{'settings':copy.deepcopy(settings),'sources':{'a.sol':{'content':'x'}}},'output':{'sources':{'a.sol':{'ast':{}}},'errors':[]}}
        for bad in ('optimizer','ast'):
            mutated=copy.deepcopy(doc)
            if bad=='optimizer':mutated['input']['settings']['optimizer']['enabled']=1
            else:mutated['output']['sources']['a.sol']['ast']=None
            with self.assertRaises(self.core.EvidenceError):self.core.source_proof(mutated,{'a.sol':V.digest(b'x')},settings,['0.8.28','0.8.28'])
    def test_abi_null_shape_not_consistent_proof(self):
        a,c=pair();a['abi']=c['abi']=None
        with self.assertRaises(ValueError):V.check_artifact(self.strict,a,c,False)
    def test_abi_and_layout_boolean_integer_rejected(self):
        for field in ('abi','storageLayout'):
            a,c=pair()
            if field=='abi':a['abi'][0]['anonymous']=0
            else:a['storageLayout']['storage'][0]['offset']=False
            with self.assertRaises(self.core.EvidenceError):V.check_artifact(self.strict,a,c,False)
    def test_raw_metadata_string_not_normalized(self):
        a,c=pair();a['rawMetadata']='{ "a": 1 }'
        with self.assertRaises(self.core.EvidenceError):V.check_artifact(self.strict,a,c,False)
    def test_deployed_code_and_reference_presence_bound(self):
        for bad in ('code','reference'):
            a,c=pair()
            if bad=='code':a['deployedBytecode']['object']='bad'
            else:del a['deployedBytecode']['immutableReferences']
            with self.assertRaises(self.core.EvidenceError):V.check_artifact(self.strict,a,c,False)
    def test_stateless_layout_requires_real_typed_state_declarations(self):
        doc={'output':{'sources':{'a.sol':{'ast':{'nodes':[{'nodeType':'ContractDefinition','id':1,'name':'A','linearizedBaseContracts':[1],'nodes':[]}]}}}}};a,c=pair();a['storageLayout']={'storage':[],'types':{}};del c['storageLayout']
        empty=self.strict.compiler_ast_has_empty_declared_layout(doc,'a.sol','A');self.assertIs(empty,True);V.check_artifact(self.strict,a,c,empty)
        doc['output']['sources']['a.sol']['ast']['nodes'][0]['nodes']=[{'nodeType':'VariableDeclaration','stateVariable':1,'constant':False}]
        empty=self.strict.compiler_ast_has_empty_declared_layout(doc,'a.sol','A');self.assertIs(empty,False)
        with self.assertRaises(self.core.EvidenceError):V.check_artifact(self.strict,a,c,empty)
    def test_only_exact_two_uncompiled_test_roots_pruned(self):
        before=['x'+str(n)+'.sol' for n in range(53)]+['test/AsyncExitLedger.t.sol','test/KeeperWorkRootLedger.t.sol'];after=before[:53];V.reviewed_graph(before,after)
        for bad in (after[:-1],after+['extra.sol'],after[:-1]+['test/AsyncExitLedger.t.sol']):
            with self.assertRaises(ValueError):V.reviewed_graph(before,bad)
    def test_original_failed_wrapper_never_promoted(self):
        r={'exit_code':2,'classification':'inconclusive','resource_abort':False,'timed_out':False,'owned_groups_confirmed_gone':True,'terminal_cancellation_cutoff_sealed':True,'cancellation_signal_count':0};V.history(r,2)
        for key,value in [('exit_code',0),('exit_code',True),('classification','success'),('terminal_cancellation_cutoff_sealed',False)]:
            bad=dict(r);bad[key]=value
            with self.assertRaises(ValueError):V.history(bad,2)
    def test_backend_actual_samples_typed_and_measured(self):
        data=dict(self.store.data);key='formal-current/simulation.backend.jsonl';row=V.json_bytes(data[key]);value=V.json_bytes(row['raw']);value['samples']=True;row['raw']=V.canonical(value).decode();data[key]=V.canonical(row)+b'\n'
        with self.assertRaises(ValueError):self.model.validate(V.Store(data).model_dir('formal-current'),self.store.j('formal-current/result.json')['metadata'],'simulation')
    def test_saved_state_trace_requires_31_shaped_states(self):
        stage=self.store.j('formal-current/simulation.json');self.assertEqual(V.trace_shape(stage),31)
        for mutation in ('count','state'):
            bad=copy.deepcopy(stage)
            if mutation=='count':bad['trace']=bad['trace'][:-1]
            else:del bad['trace'][0]['args']
            with self.assertRaises(ValueError):V.trace_shape(bad)
    def test_exact_REGTYPE_rejects_AREG_even_with_valid_outer_hash(self):
        def mutate(info):info.type=tarfile.AREGTYPE
        with self.assertRaisesRegex(ValueError,r'^noncanonical regular tar metadata$'):self.archive([('raw.json',b'{}')],[{'member':'raw.json','bytes':2,'sha256':V.digest(b'{}')}],mutate)
    def test_unknown_PAX_key_rejected_even_with_valid_outer_hash(self):
        def mutate(info):info.pax_headers={'comment':'not-canonical'}
        with self.assertRaisesRegex(ValueError,r'^unapproved PAX metadata$'):self.archive([('raw.json',b'{}')],[{'member':'raw.json','bytes':2,'sha256':V.digest(b'{}')}],mutate)
    def test_normalized_relative_name_required_even_with_valid_outer_hash(self):
        with self.assertRaisesRegex(ValueError,r'^noncanonical relative tar name$'):self.archive([('./raw.json',b'{}')],[{'member':'raw.json','bytes':2,'sha256':V.digest(b'{}')}])
    def test_long_name_path_only_PAX_is_legitimate(self):
        name='long/'+('a'*110)+'.json';self.assertEqual(self.archive([(name,b'{}')],[{'member':name,'bytes':2,'sha256':V.digest(b'{}')}]),{name:b'{}'})
if __name__=='__main__':unittest.main()
