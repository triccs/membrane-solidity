#!/usr/bin/env python3
"""Pure compile-profile/parser controls; no javac,Java,PS,lsof or server jobs."""
import ast,copy,importlib.util,json,struct,sys,tempfile,unittest
from pathlib import Path
sys.dont_write_bytecode=True
def load(path,name):
    s=importlib.util.spec_from_file_location(name,path);m=importlib.util.module_from_spec(s);s.loader.exec_module(m);return m
C=load('/private/tmp/keeper-binding-loopback-classcheck.py','loopback_classcheck_controls')
D=load('/private/tmp/keeper-binding-loopback-compile.py','loopback_compile_controls')
previous=load('/private/tmp/test_keeper_binding_b1.py','loopback_existing_pure_controls')
def method(name,desc,access,ins):return dict(name=name,desc=desc,access=access,instructions=ins)
def metadata():
    # Synthetic parser-contract metadata,not generated/verified JVM class files.
    outer=dict(name=C.OUTER,super='java/lang/Object',major=61,minor=0,access=0x31,interfaces=[],source=[C.OUTER+'.java'],
               fields=[dict(access=0x1a,name='LOOPBACK',desc='Ljava/net/InetAddress;')])
    get=('java/net/InetAddress','getByAddress','([B)Ljava/net/InetAddress;');field=(C.OUTER,'LOOPBACK','Ljava/net/InetAddress;')
    init=[(7,None),(0xbc,8),(0x59,None),(3,None),(0x10,127),(0x54,None),(0x59,None),(4,None),(3,None),(0x54,None),
          (0x59,None),(5,None),(3,None),(0x54,None),(0x59,None),(6,None),(4,None),(0x54,None),(0xb8,get),(0xb3,field),
          (0xb7,('java/lang/ExceptionInInitializerError','<init>','(Ljava/lang/Throwable;)V'))]
    main=[('java/lang/IllegalArgumentException','<init>','(Ljava/lang/String;)V'),('java/lang/Integer','parseInt','(Ljava/lang/String;)I'),
          ('java/lang/IllegalArgumentException','<init>','(Ljava/lang/String;)V'),(C.INNER,'<init>','(I)V'),(C.RPC,'main','([Ljava/lang/String;)V')]
    outer['methods']=[method('<init>','()V',1,[(0xb7,('java/lang/Object','<init>','()V'))]),method('<clinit>','()V',8,init),
                      method('main','([Ljava/lang/String;)V',9,[(0xb8,x) for x in main])]
    cc=[(C.INNER,'port','()I'),('java/net/InetSocketAddress','<init>','(Ljava/net/InetAddress;I)V'),
        ('io/grpc/netty/NettyServerBuilder','forAddress','(Ljava/net/SocketAddress;)Lio/grpc/netty/NettyServerBuilder;'),
        ('io/grpc/protobuf/services/ProtoReflectionService','newInstance','()Lio/grpc/BindableService;'),
        ('io/grpc/ServerBuilder','addService','(Lio/grpc/BindableService;)Lio/grpc/ServerBuilder;'),
        ('io/grpc/ServerBuilder','maxInboundMessageSize','(I)Lio/grpc/ServerBuilder;')]
    ins=[(0xbb,'java/net/InetSocketAddress'),(0xb2,field),*[(0xb6,x) for x in cc],(0x12,1<<30),(0xb0,None)]
    inner=dict(name=C.INNER,super=C.RPC,major=61,minor=0,access=0x20,interfaces=[],fields=[],source=[C.OUTER+'.java'],
               methods=[method('<init>','(I)V',0,[(0xb7,(C.RPC,'<init>','(I)V'))]),method('builder','()Lio/grpc/ServerBuilder;',1,ins)])
    for cls in [outer,inner]:cls['references']=[value for m in cls['methods'] for op,value in m['instructions'] if op in (0xb2,0xb3,0xb6,0xb7,0xb8,0xb9)]
    return outer,inner
def tiny_class():
    def utf(s):b=s.encode();return b'\x01'+struct.pack('>H',len(b))+b
    pool=utf('Fixture')+b'\x07\x00\x01'+utf('java/lang/Object')+b'\x07\x00\x03'
    return b'\xca\xfe\xba\xbe'+struct.pack('>HHH',0,61,5)+pool+struct.pack('>HHHHHHH',0x21,2,4,0,0,0,0)
class CompileControls(unittest.TestCase):
    def test_classfile_reader_positive_and_truncation(self):
        raw=tiny_class();out=C.parse(raw);self.assertEqual(out['name'],'Fixture');self.assertEqual(out['major'],61)
        for bad in [b'',b'bad!',raw[:-1],raw+b'junk',raw[:12]]:
            with self.subTest(length=len(bad)),self.assertRaises(ValueError):C.parse(bad)
    def test_api_metadata_positive_and_transport_only(self):
        out=C.verify(*metadata());self.assertEqual(out['binding'],'literal127.0.0.1');self.assertIn('no server runtime assertion',out['scope'])
    def test_api_readback_rejects_identity_and_overrides(self):
        for fault in ['major','super','source','field','services','builder-access','constructor','limit','wildcard-constructor','forPort','unused-forPort','reflection','literal','overwrite']:
            with self.subTest(fault=fault),self.assertRaises(ValueError):
                outer,inner=metadata();om={m['name']:m for m in outer['methods']};im={m['name']:m for m in inner['methods']}
                if fault=='major':inner['major']=60
                elif fault=='super':inner['super']='OtherServer'
                elif fault=='source':outer['source']=['Other.java']
                elif fault=='field':inner['fields']=[dict(name='config',desc='Ljava/lang/Object;',access=1)]
                elif fault=='services':inner['methods'].append(method('services','()V',1,[]))
                elif fault=='builder-access':im['builder']['access']=9
                elif fault=='constructor':im['<init>']['instructions']=[(0xb7,(C.RPC,'<init>','()V'))]
                elif fault=='limit':im['builder']['instructions'][-2]=(0x12,1<<29)
                elif fault=='wildcard-constructor':im['builder']['instructions'][3]=(0xb7,('java/net/InetSocketAddress','<init>','(I)V'))
                elif fault=='forPort':im['builder']['instructions'][4]=(0xb8,('io/grpc/netty/NettyServerBuilder','forPort','(I)Lio/grpc/netty/NettyServerBuilder;'))
                elif fault=='unused-forPort':inner['references'].append(('io/grpc/netty/NettyServerBuilder','forPort','(I)Lio/grpc/netty/NettyServerBuilder;'))
                elif fault=='reflection':im['builder']['instructions'][5]=(0xb8,('Fake','newInstance','()Lio/grpc/BindableService;'))
                elif fault=='literal':om['<clinit>']['instructions'][4]=(0x10,0)
                elif fault=='overwrite':om['<clinit>']['instructions'].append((0xb3,(C.OUTER,'LOOPBACK','Ljava/net/InetAddress;')))
                C.verify(outer,inner)
    def test_instruction_reader_rejects_truncated_or_dynamic(self):
        for raw in [b'\xb8',b'\xba\x00\x01\x00\x00',b'\xaa',b'\xc4']:
            with self.subTest(raw=raw),self.assertRaises(ValueError):C.instructions(raw,lambda i:i)
    def test_exact_compiler_command_and_class_inventory(self):
        plan={'pins':{'javac':{'path':'/pinned/javac'},'apalache_jar':{'path':'/cached/apalache.jar'}}}
        cmd=D.command(plan,Path('/private/tmp/synthetic-helper'))
        self.assertEqual(cmd[0],'/pinned/javac');self.assertIn('-J-Xmx256m',cmd);self.assertIn('-proc:none',cmd)
        self.assertEqual(cmd[cmd.index('--release')+1],'17');self.assertNotIn('-jar',cmd);self.assertNotIn('server',cmd)
        with tempfile.TemporaryDirectory(dir='/private/tmp') as d:
            run=Path(d);(run/'classes').mkdir();(run/'classes/extra.class').write_bytes(b'x')
            with self.assertRaises(ValueError):D.outputs(run,C)
    def test_helper_cap_and_no_implicit_enable(self):
        self.assertEqual(D.CAP,64*1024**2);self.assertEqual(D.ACTIVE+1024**2,D.CAP);self.assertLessEqual(2*D.RECEIPT,1024**2)
        with tempfile.TemporaryDirectory(dir='/private/tmp') as d:
            run=Path(d)
            with (run/'sparse').open('wb') as f:f.truncate(D.CAP+1)
            self.assertEqual(D.publish(run,{'exit_code':0,'classification':'synthetic'}),86)
            self.assertEqual(json.loads((run/'result.json').read_text())['classification'],'inconclusive')
        tree=ast.parse(Path('/private/tmp/keeper-binding-loopback-compile.py').read_text())
        launches=[n for n in ast.walk(tree) if isinstance(n,ast.Call) and isinstance(n.func,ast.Attribute) and n.func.attr=='execute']
        self.assertEqual(len(launches),1);self.assertIsInstance(launches[0].args[0],ast.Name);self.assertEqual(launches[0].args[0].id,'cmd')
        self.assertFalse(any(isinstance(n,ast.Call) and isinstance(n.func,ast.Attribute) and n.func.attr in ('Popen','system','execv','execl') for n in ast.walk(tree)))
def load_tests(loader,tests,pattern):
    tests.addTests(loader.loadTestsFromTestCase(previous.Controls));return tests
if __name__=='__main__':unittest.main(verbosity=2)
