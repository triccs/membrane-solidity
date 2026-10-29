"""Pure Python old/new module injection replay; no compiler/native entrypoint.
Run only after reviewed safe extraction, with authenticated source files retained.
"""
import argparse,hashlib,importlib.util,json,sys,unittest
from pathlib import Path
OLD='proof-hardening-beforeimages/before-core-proof-hardening-d91f10b064064900a64c5c59284652f8'
NEW='proof-hardening-final'
PINS={'old':{'mutation_core.py':'5c42672a4f7e5062d8cabba10383f314b7431fe6fa790f947d993e61098cf29c','run_one_mutant.py':'a2eca273787c312c76a97c0deeee953cba381b39750b94138943b36de9e0b236'},'new':{'mutation_core.py':'aa1ee58a323e08c2e41b7946f79d973a0525188d932cae491268b5ecf20ead65','run_one_mutant.py':'d5e7de734c82c8fd5f016e679aff94b28f8b432b0336253454884dcf1d985a6c'}}
TEST_SHA='73d29a09cdd806a13a4a69d67464ebf6ed64623639c8fc264a7bfd059fcb3414'
def load(name,path,pin):
 if path.is_symlink() or hashlib.sha256(path.read_bytes()).hexdigest()!=pin:raise ValueError('replay source pin differs')
 spec=importlib.util.spec_from_file_location(name,path);module=importlib.util.module_from_spec(spec);sys.modules[name]=module;spec.loader.exec_module(module);return module
if __name__=='__main__':
 p=argparse.ArgumentParser();p.add_argument('--root',type=Path,required=True);p.add_argument('--epoch',choices=['old','new'],required=True);a=p.parse_args();sys.dont_write_bytecode=True
 prefix=OLD if a.epoch=='old' else NEW
 for name,filename in [('mutation_core','mutation_core.py'),('run_one_mutant','run_one_mutant.py')]:load(name,a.root/prefix/filename,PINS[a.epoch][filename])
 module=load('test_compiler_evidence_controls',a.root/NEW/'test_compiler_evidence_controls.py',TEST_SHA)
 result=unittest.TextTestRunner(verbosity=2).run(unittest.defaultTestLoader.loadTestsFromModule(module))
 print(json.dumps({'epoch':a.epoch,'tests_run':result.testsRun,'assertion_failures':len(result.failures),'errors':len(result.errors),'scope':'Pure source-injected controls; old API-absence/shape errors distinct from acceptance failures; not a native replay'}))
 sys.exit(0 if result.wasSuccessful() else 1)
