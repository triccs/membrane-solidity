#!/usr/bin/env python3
"""18 pure controls: original16 unchanged plus2 authentic class-byte controls.
Structural/API sanity under reviewed source+pinned javac only;no dataflow or
runtime binding proof. This wrapper invokes no native tool or server.
"""
import hashlib,importlib.util,json,stat,sys,unittest
from pathlib import Path
sys.dont_write_bytecode=True
RUN=Path('/private/tmp/keeper-binding-loopback-compile-ab0dea9e31a54f439baf6247a6ab15f8')
FIXTURES=Path('/private/tmp/keeper-binding-loopback-compiled-fixtures')
RECEIPT_SHA='2cbf0c0ef7fe61f363fb988eba5cb996e84d3054ab7a410edd73571cf992727c'
LAUNCH_SHA='54d72d22b34986269a1982f9c825331e46a955a4cda15b38a08636d93483e0ae'
PLAN_SHA='618704b2ccb63c9fbffdc257b8f629ca8664caac29fd549785c7aa2b8063e46c'
EXPECTED={'KeeperBindingLoopbackServer.class': (1183, '7babdf2a913d041575cca8982d7931aa3861e348fc8f8e29ea274006c7b74b70'), 'KeeperBindingLoopbackServer$1.class': (1099, '039848655f5203ab86a20b492ef6867adab9f1710868eff24844fef9ef763827')}
LEAF_PINS={'javac': {'path': '/opt/homebrew/Cellar/openjdk@17/17.0.19/libexec/openjdk.jdk/Contents/Home/bin/javac', 'resolved': '/opt/homebrew/Cellar/openjdk@17/17.0.19/libexec/openjdk.jdk/Contents/Home/bin/javac', 'bytes': 69792, 'sha256': 'ffb7e2e024261824e06f1e22704843d36d520125355426c637a19ec8984cbba7'}, 'java': {'path': '/opt/homebrew/Cellar/openjdk@17/17.0.19/libexec/openjdk.jdk/Contents/Home/bin/java', 'resolved': '/opt/homebrew/Cellar/openjdk@17/17.0.19/libexec/openjdk.jdk/Contents/Home/bin/java', 'bytes': 69888, 'sha256': '72302b3eea3b3eed386ab97ff4987156dbc7e3f1243d28a4cc7f4c5a948a9c3f'}, 'java_release': {'path': '/opt/homebrew/Cellar/openjdk@17/17.0.19/libexec/openjdk.jdk/Contents/Home/release', 'resolved': '/opt/homebrew/Cellar/openjdk@17/17.0.19/libexec/openjdk.jdk/Contents/Home/release', 'bytes': 1252, 'sha256': '2733cd698c75e9ef9323cd4666f117bd98aa3863a31000d3c335c2d68e86c554'}, 'java_modules': {'path': '/opt/homebrew/Cellar/openjdk@17/17.0.19/libexec/openjdk.jdk/Contents/Home/lib/modules', 'resolved': '/opt/homebrew/Cellar/openjdk@17/17.0.19/libexec/openjdk.jdk/Contents/Home/lib/modules', 'bytes': 128729841, 'sha256': 'e91f7571afeace0f635807be6e317c68daa069c959f510c565daa035366947c5'}, 'java_vm': {'path': '/opt/homebrew/Cellar/openjdk@17/17.0.19/libexec/openjdk.jdk/Contents/Home/lib/server/libjvm.dylib', 'resolved': '/opt/homebrew/Cellar/openjdk@17/17.0.19/libexec/openjdk.jdk/Contents/Home/lib/server/libjvm.dylib', 'bytes': 14376896, 'sha256': 'edf9ad27c42bb501fa17f4457533cd325ea12a352d27d17e9b91b3c26e2fcae7'}, 'apalache_jar': {'path': '/Users/EBmic/.quint/apalache-dist-0.56.1/apalache/lib/apalache.jar', 'resolved': '/Users/EBmic/.quint/apalache-dist-0.56.1/apalache/lib/apalache.jar', 'bytes': 135998905, 'sha256': '4753c0ebb2cbb266e2c6ac19ab5ca3827d726cc80fd1fc5d7c1eeb64736cd60b'}, 'python': {'path': '/opt/homebrew/opt/python@3.14/bin/python3.14', 'resolved': '/opt/homebrew/Cellar/python@3.14/3.14.7/Frameworks/Python.framework/Versions/3.14/bin/python3.14', 'bytes': 34640, 'sha256': 'f245e89c269b4f4b92efced9c0ef59677a12467c62b9aa370151fdb12938adb6'}, 'source': {'path': '/private/tmp/KeeperBindingLoopbackServer.java', 'resolved': '/private/tmp/KeeperBindingLoopbackServer.java', 'bytes': 1436, 'sha256': '6dc0ff85a707e322afc6feba0bb8620aaea3bda36268303b2d5216c35e26fec4'}, 'source_review_archive': {'path': '/private/tmp/KeeperBindingLoopbackServer.java.SOURCE-REVIEWED-PRECOMPILE', 'resolved': '/private/tmp/KeeperBindingLoopbackServer.java.SOURCE-REVIEWED-PRECOMPILE', 'bytes': 1436, 'sha256': '6dc0ff85a707e322afc6feba0bb8620aaea3bda36268303b2d5216c35e26fec4'}, 'guard': {'path': '/private/tmp/carry-l6-replay-restore-20261028-d12e7e05b16645c9a9e88c4e1778215e/pins/guard.py', 'resolved': '/private/tmp/carry-l6-replay-restore-20261028-d12e7e05b16645c9a9e88c4e1778215e/pins/guard.py', 'bytes': 28947, 'sha256': '07915a155e307eb47fa796264f52ee8f35d490f156832fad150eeae293a37b89'}, 'deadline': {'path': '/private/tmp/carry-l6-replay-restore-20261028-d12e7e05b16645c9a9e88c4e1778215e/pins/helper.py', 'resolved': '/private/tmp/carry-l6-replay-restore-20261028-d12e7e05b16645c9a9e88c4e1778215e/pins/helper.py', 'bytes': 7526, 'sha256': '68dd3b6f654615563dc3c9c113ca6354340766ef1caf9192898e88bc6cc7a9de'}, 'ps': {'path': '/bin/ps', 'resolved': '/bin/ps', 'bytes': 170816, 'sha256': '5c4fc5869083424097c3593818d465f92eae080ea976acf026a30e7a960174cd'}, 'memory_pressure': {'path': '/usr/bin/memory_pressure', 'resolved': '/usr/bin/memory_pressure', 'bytes': 135248, 'sha256': '802128d306c957a2ee2f9b87d33cd131162f82d7c7059fb809b7493c4d98fd0c'}, 'sysctl': {'path': '/usr/sbin/sysctl', 'resolved': '/usr/sbin/sysctl', 'bytes': 119280, 'sha256': '7c163310feced0fae2cc225e96cb98fb57528b62f5eeccbfde4100275b61baca'}, 'base_adapter': {'path': '/private/tmp/keeper-binding-quint-stage-a.py', 'resolved': '/private/tmp/keeper-binding-quint-stage-a.py', 'bytes': 16556, 'sha256': 'c22da1decbf90609977d76640cf17d1cc60f53ce6d0a26ab6681272ead99a050'}, 'quint_cli': {'path': '/opt/homebrew/lib/node_modules/@informalsystems/quint/dist/src/cli.js', 'resolved': '/opt/homebrew/lib/node_modules/@informalsystems/quint/dist/src/cli.js', 'bytes': 16807, 'sha256': 'ac12595b1cb7253feec93c79417615c6eb20fc3b6a3df35c5e3530b24e90a501'}, 'classcheck': {'path': '/private/tmp/keeper-binding-loopback-classcheck.py', 'resolved': '/private/tmp/keeper-binding-loopback-classcheck.py', 'bytes': 8102, 'sha256': 'dddb87c107fd3dc849f738a761414f9038e56c322ad7a58f46444587a8faf282'}, 'driver': {'path': '/private/tmp/keeper-binding-loopback-compile.py', 'resolved': '/private/tmp/keeper-binding-loopback-compile.py', 'bytes': 9996, 'sha256': 'b0bb2d6d67314082b95024706dfcb5bc8cd6cdd1dc8e9491e1c8694a43c5f847'}, 'controls': {'path': '/private/tmp/test_keeper_binding_loopback_compile.py', 'resolved': '/private/tmp/test_keeper_binding_loopback_compile.py', 'bytes': 8040, 'sha256': '7dc2b54ab360755dd04e278c7b94576ce6d864f3d8c3d8dca97b23e6df5eb490'}, 'b1_controls': {'path': '/private/tmp/test_keeper_binding_b1.py', 'resolved': '/private/tmp/test_keeper_binding_b1.py', 'bytes': 12479, 'sha256': '70196fe3ae22c776b46545db5d6f6112fc2278afb272f436f685db6de0b87159'}, 'b1_quarantine': {'path': '/private/tmp/keeper-binding-b1.py', 'resolved': '/private/tmp/keeper-binding-b1.py', 'bytes': 17445, 'sha256': '44ec6ec1bb812d007732155d24ea9d441abc529f886de9fc50daa15c1fd86518'}, 'b1_hold': {'path': '/private/tmp/keeper-binding-b1-HOLD.json', 'resolved': '/private/tmp/keeper-binding-b1-HOLD.json', 'bytes': 1617, 'sha256': 'cfc1193b2d4d432981311e3381e7f4026e1d34517b76c4e139da94cfc42815a5'}, 'bind_finding': {'path': '/private/tmp/keeper-binding-apalache-bind-finding.md', 'resolved': '/private/tmp/keeper-binding-apalache-bind-finding.md', 'bytes': 3233, 'sha256': '02822f1558f95c92f35bb2e5cbe949ccdc29c6ae772aa1b8a4923f07a5f38b8a'}}
CORE_SHA='0c53d7ec83f70a9c67e96d3882ee39c896a38e756aaffdc19d6c2836ed7aecd4'
def need(ok,why):
    if not ok:raise ValueError(why)
def digest(p):
    h=hashlib.sha256()
    with p.open('rb') as f:
        for block in iter(lambda:f.read(65536),b''):h.update(block)
    return h.hexdigest()
def validate_inputs():
    need(digest(RUN/'result.json')==RECEIPT_SHA,'compile receipt changed')
    need(digest(RUN/'launch.json')==LAUNCH_SHA,'compile launch evidence changed')
    receipt=json.loads((RUN/'result.json').read_text());launch=json.loads((RUN/'launch.json').read_text())
    need(type(receipt.get('exit_code')) is int and receipt['exit_code']==0,'compile actual exit')
    need(receipt.get('classification')=='loopback-helper-compiled-api-checked-not-runtime-tested-parent-review-required','compile classification')
    for key,want in [('resource_abort',False),('timed_out',False),('owned_groups_confirmed_gone',True),('terminal_cancellation_cutoff_sealed',True)]:
        need(receipt.get(key) is want,'compile receipt '+key)
    need(receipt.get('plan_sha256')==PLAN_SHA,'compile plan binding')
    need(launch['pins']['pins']==LEAF_PINS,'frozen compile leaf pins changed')
    need(receipt['before_sha256']==receipt['after_sha256']=={k:v['sha256'] for k,v in LEAF_PINS.items()},'compile input before/after pins')
    for key,item in LEAF_PINS.items():
        p=Path(item['path']);need(p.is_file() and str(p.resolve())==item['resolved'] and p.stat().st_size==item['bytes'] and digest(p)==item['sha256'],'changed leaf pin: '+key)
    need(digest(Path('/private/tmp/keeper-binding-b1-core.py'))==CORE_SHA,'inherited core changed')
    need(digest(RUN/'KeeperBindingLoopbackServer.java')==LEAF_PINS['source']['sha256'],'compiled source copy changed')
    need(FIXTURES.is_dir() and not FIXTURES.is_symlink(),'fixture directory identity')
    need(set(p.name for p in FIXTURES.iterdir())==set(EXPECTED),'fixture inventory')
    need(stat.S_IMODE(FIXTURES.stat().st_mode)==0o555,'fixture directory not read-only')
    for name,(size,want) in EXPECTED.items():
        f=FIXTURES/name;original=RUN/'classes'/name
        need(not f.is_symlink() and stat.S_IMODE(f.stat().st_mode)==0o444,'fixture not immutable read-only copy')
        need(f.stat().st_size==size and digest(f)==want and f.read_bytes()==original.read_bytes(),'class fixture/original mismatch')
        need(receipt['compiled']['class_sha256'][name]==want and receipt['compiled']['class_bytes'][name]==size,'receipt class pin mismatch')
validate_inputs()
def load(path,name):
    spec=importlib.util.spec_from_file_location(name,path);module=importlib.util.module_from_spec(spec);spec.loader.exec_module(module);return module
original=load('/private/tmp/test_keeper_binding_loopback_compile.py','loopback_original16_unchanged')
C=original.C
class CompiledByteControls(unittest.TestCase):
    def test_authentic_class_bytes_parse_code_pool_and_verify(self):
        outer=C.parse((FIXTURES/'KeeperBindingLoopbackServer.class').read_bytes())
        inner=C.parse((FIXTURES/'KeeperBindingLoopbackServer$1.class').read_bytes())
        clinit=next(m for m in outer['methods'] if m['name']=='<clinit>')
        builder=next(m for m in inner['methods'] if m['name']=='builder')
        get=('java/net/InetAddress','getByAddress','([B)Ljava/net/InetAddress;')
        address=('io/grpc/netty/NettyServerBuilder','forAddress','(Ljava/net/SocketAddress;)Lio/grpc/netty/NettyServerBuilder;')
        self.assertIn((0xb8,get),clinit['instructions']);self.assertIn(get,outer['references'])
        self.assertIn((0xb8,address),builder['instructions']);self.assertIn(address,inner['references'])
        result=C.verify(outer,inner)
        self.assertEqual(result['major'],61);self.assertEqual(result['max_message_bytes'],1<<30)
        self.assertEqual(result['binding'],'literal127.0.0.1');self.assertIn('no server runtime assertion',result['scope'])
    def test_authentic_byte_mutation_rejects_changed_loopback_literal(self):
        raw=(FIXTURES/'KeeperBindingLoopbackServer.class').read_bytes()
        prefix=bytes.fromhex('07 bc 08 59 03 10 7f 54 59 04 03 54 59 05 03 54 59 06 04 54')
        self.assertEqual(raw.count(prefix),1,'authentic initializer byte window must be unique')
        offset=raw.index(prefix)+6;mutated=raw[:offset]+b'\x00'+raw[offset+1:]
        self.assertEqual(sum(a!=b for a,b in zip(raw,mutated)),1)
        outer=C.parse(mutated);inner=C.parse((FIXTURES/'KeeperBindingLoopbackServer$1.class').read_bytes())
        clinit=next(m for m in outer['methods'] if m['name']=='<clinit>')
        self.assertEqual(clinit['instructions'][4],(0x10,0))
        with self.assertRaisesRegex(ValueError,r'^literal127\.0\.0\.1 initializer differs$'):C.verify(outer,inner)
def load_tests(loader,tests,pattern):
    suite=loader.loadTestsFromModule(original)
    need(suite.countTestCases()==16,'original suite must still contain16 controls')
    suite.addTests(loader.loadTestsFromTestCase(CompiledByteControls))
    need(suite.countTestCases()==18,'wrapper suite must contain18 controls');return suite
if __name__=='__main__':unittest.main(verbosity=2)
