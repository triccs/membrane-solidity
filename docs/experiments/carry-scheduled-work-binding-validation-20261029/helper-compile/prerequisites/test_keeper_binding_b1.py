#!/usr/bin/env python3
"""Pure B1 validator/lifecycle controls. No Java,Node,PS,lsof or native subprocess."""
import copy, importlib.util, json, sys, tempfile, unittest
from pathlib import Path
sys.dont_write_bytecode=True
def load(path,name):
    s=importlib.util.spec_from_file_location(name,path);m=importlib.util.module_from_spec(s);s.loader.exec_module(m);return m
C=load('/private/tmp/keeper-binding-b1-core.py','b1_core_controls')
R=load('/private/tmp/keeper-binding-b1.py','b1_runner_controls')
def manual_trace(roots=None):
    # Independent literal fixture: shares1/basis0;first receipt1,second receipt2.
    e=dict(kind=0,caller=0,root=0,ticket=0,epoch=0,shares=0,basis=0,receipt=0)
    d=dict(exists=False,root=0,shares=0,basis=0,phase=0,ticket=0,epoch=0,start=e,terminal=e)
    t=dict(state=0,shares=0,basis=0,receipt=0)
    f=dict(id=0,operation=0,epoch=0,count=0,balance=0,supply=0,receipts=0)
    s=dict(ds=[d,d],ts=[t,t],entered=False,hasActive=False,active=0,epoch=0,count=0,childActive=0,balance=4,supply=4,flight=f)
    roots=[0,1] if roots is None else roots
    v=dict(s=copy.deepcopy(s),before=copy.deepcopy(s),saved=copy.deepcopy(s),roots=roots[:],originalRoots=roots[:]);states=[copy.deepcopy(v)]
    def emit(change,begin=False):
        before=copy.deepcopy(v['s']);change(v['s']);v['before']=before
        if begin:v['saved']=copy.deepcopy(before)
        states.append(copy.deepcopy(v))
    for i in (0,1):
        emit(lambda s:s['ds'].__setitem__(i,copy.deepcopy(dict(d,exists=True,root=roots[i],shares=1,basis=0,phase=1))))
        emit(lambda s:s.update(entered=True,flight=dict(f,id=i,operation=1,epoch=i,count=i,balance=4-i,supply=4-i)),True)
        def burn(s):s.update(count=i+1,epoch=i+1,childActive=i+1,balance=3-i,supply=3-i);s['ts'][i]=dict(state=1,shares=1,basis=0,receipt=0)
        emit(burn)
        def started(s):
            s['ds'][i].update(phase=2,ticket=i+1,epoch=i+1,start=dict(kind=1,caller=1,root=roots[i],ticket=i+1,epoch=i+1,shares=1,basis=0,receipt=0))
            s.update(entered=False,hasActive=True,active=i,flight=copy.deepcopy(f))
        emit(started)
        emit(lambda s:s.update(entered=True,flight=dict(f,id=i,operation=2,epoch=i+1,count=i+1)),True)
        def settle(s):s['childActive']=0;s['ts'][i].update(state=2,receipt=i+1)
        emit(settle)
        def finished(s):
            s['ds'][i].update(phase=3,terminal=dict(kind=2,caller=1,root=roots[i],ticket=i+1,epoch=i+1,shares=1,basis=0,receipt=i+1))
            s.update(entered=False,hasActive=False,flight=copy.deepcopy(f))
        emit(finished)
    return {'vars':['s','before','saved','roots','originalRoots'],'states':[dict(x,**{'#meta':{'index':i}}) for i,x in enumerate(states)]}
def fixture():
    baseline={'modules':[{'name':'keeper_scheduled_work_binding','declarations':[{'kind':'var','name':'s'}]}]}
    def atom(k,v):return {'kind':k,('name' if k=='name' else 'value'):v}
    def app(o,*a):return {'kind':'app','opcode':o,'args':list(a)}
    phase=lambda i:app('field',app('nth',app('field',atom('name','s'),atom('str','ds')),atom('int',i)),atom('str','phase'))
    expr=app('and',app('not',app('and',app('eq',phase(0),atom('int',3)),app('eq',phase(1),atom('int',3)))))
    ds=[{'name':'q::init','expr':atom('name','init')},{'name':'q::step','expr':atom('name','step')},{'name':'q::inv','expr':expr}]
    compiled=json.dumps({'stage':'compiling','modules':[{'name':'keeper_scheduled_work_binding','declarations':ds}]})
    cfg={'input':{'source':{'type':'string','format':'qnt','content':compiled}},'checker':{'length':14,'init':'q::init','next':'q::step','inv':['q::inv'],'tuning':{'search.simulation':'false'}}}
    trace=manual_trace();rpc=[{'type':'request','source_sha256':C.MODEL_SHA,'before_compile':copy.deepcopy(baseline),'compiled_output':compiled,'config':cfg},
        {'type':'response','isRight':False,'value':{'explanation':'found a counterexample','errors':[],'traces':[copy.deepcopy(trace)]}}]
    cli={'stage':'verifying','status':'violation','errors':[],'trace':[{} for _ in range(15)]}
    return cli,1,rpc,trace,baseline,C.MODEL_SHA
class Controls(unittest.TestCase):
    def test_literal_positive_fourteen_edges(self):
        out=C.receipt_check(*fixture());self.assertEqual(out['transitions'],14);self.assertEqual(out['target'],'both-executed')
        self.assertEqual(len(out['actions']),14);self.assertIn('not safety',out['scope'])
        self.assertTrue(C.trace_check(manual_trace([0,0]))['root_collision'])
    def test_each_middle_edge_is_checked(self):
        for i in range(1,15):
            with self.subTest(state=i),self.assertRaises(ValueError):
                trace=manual_trace();trace['states'][i]['s']['balance']+=1;C.trace_check(trace)
    def test_trace_shapes_endpoint_counts_and_types(self):
        for fault in ['13','16','target','init','ticket','index','bool','float','saved','root','vars']:
            with self.subTest(fault=fault),self.assertRaises(ValueError):
                t=manual_trace()
                if fault=='13':t['states'].pop()
                elif fault=='16':t['states'].append(copy.deepcopy(t['states'][-1]))
                elif fault=='target':t['states'][-1]['s']['ds'][1]['phase']=4
                elif fault=='init':t['states'][0]['s']['balance']=5
                elif fault=='ticket':t['states'][-1]['s']['ds'][1]['ticket']=1
                elif fault=='index':t['states'][7]['#meta']['index']=6
                elif fault=='bool':t['states'][0]['s']['count']=False
                elif fault=='float':t['states'][1]['s']['balance']=4.0
                elif fault=='saved':t['states'][6]['saved']['count']=100
                elif fault=='root':t['states'][8]['roots'][0]=1
                elif fault=='vars':t['vars'][0]='unknown'
                C.trace_check(t)
        for raw in ['{"x":1,"x":2}','{"x":NaN}']:
            with self.assertRaises(ValueError):C.strict(raw)
        for value in [{'#bigint':'01'},{'#bigint':True},{'#bigint':'-0'},{'#map':[]}]:
            with self.assertRaises(ValueError):C.decode(value)
    def test_actual_request_binding_and_goal(self):
        for fault in ['source','before','content','length','float-length','init','next','inv','simulation','goal']:
            with self.subTest(fault=fault),self.assertRaises(ValueError):
                args=list(fixture());r=args[2][0];cfg=r['config']
                if fault=='source':r['source_sha256']='0'*64
                elif fault=='before':r['before_compile']['modules']=[]
                elif fault=='content':cfg['input']['source']['content']='{}'
                elif fault=='length':cfg['checker']['length']=13
                elif fault=='float-length':cfg['checker']['length']=14.0
                elif fault in ('init','next'):cfg['checker'][fault]='other'
                elif fault=='inv':cfg['checker']['inv']=['safety']
                elif fault=='simulation':cfg['checker']['tuning']['search.simulation']='true'
                elif fault=='goal':
                    p=json.loads(r['compiled_output']);p['modules'][0]['declarations'][2]['expr']={'kind':'bool','value':False}
                    r['compiled_output']=cfg['input']['source']['content']=json.dumps(p)
                C.receipt_check(*args)
    def test_expected_failure_is_not_any_nonzero_exit(self):
        for fault in ['exit0','bool-exit','failure','deadlock','right','no-trace','other-trace','two-responses']:
            with self.subTest(fault=fault),self.assertRaises(ValueError):
                a=list(fixture())
                if fault=='exit0':a[1]=0
                elif fault=='bool-exit':a[1]=True
                elif fault=='failure':a[0]['status']='failure'
                elif fault=='deadlock':a[2][1]['value']['explanation']='reached a deadlock'
                elif fault=='right':a[2][1]['isRight']=True
                elif fault=='no-trace':a[2][1]['value']['traces']=[]
                elif fault=='other-trace':a[2][1]['value']['traces'][0]['states'][-1]['s']['count']=1
                elif fault=='two-responses':a[2].append(copy.deepcopy(a[2][1]))
                C.receipt_check(*a)
    def test_listener_and_cleanup_only_registered_handle(self):
        rows=R.listener_rows('p123\nf6\nn127.0.0.1:18222\n',18222)
        self.assertTrue(R.owner_ok(rows,123,18222));self.assertFalse(R.owner_ok(rows,456,18222))
        self.assertTrue(R.owner_ok(R.listener_rows('p123\nn[::1]:18222\n',18222),123,18222))
        self.assertFalse(R.owner_ok(rows,123,18223))
        for address in ['*','0.0.0.0','[::]','192.168.1.10','127.0.0.2','[::ffff:127.0.0.1]']:
            with self.subTest(address=address),self.assertRaises(ValueError):
                R.listener_rows('p123\nn'+address+':18222\n',18222)
        forged=[{'pid':123,'name':'*:18222','address':'127.0.0.1'}]
        self.assertFalse(R.owner_ok(forged,123,18222))
        for raw in ['p123\nn127.0.0.1:99\n','n127.0.0.1:18222\n','cforeign\n']:
            with self.assertRaises(ValueError):R.listener_rows(raw,18222)
        class Child:
            pid=123;returncode=None;signals=0
            def poll(self):return self.returncode
            def terminate(self):self.signals+=1;self.returncode=-15
            def wait(self,timeout):return self.returncode
        own=Child();other=Child();registry={'server':(own,123)}
        with self.assertRaises(ValueError):R.stop_owned(registry,'server',other)
        self.assertEqual(other.signals,0);R.stop_owned(registry,'server',own);self.assertEqual(own.signals,1)
    def test_shared_clock_and_cap_math(self):
        R.check_clock(600,[],lambda:599)
        with self.assertRaises(TimeoutError):R.check_clock(600,[],lambda:600)
        with self.assertRaises(InterruptedError):R.check_clock(600,[15],lambda:1)
        self.assertEqual(R.CAP,256*1024**2);self.assertEqual(R.ACTIVE_CAP+1024**2,R.CAP)
        self.assertLessEqual(2*R.RECEIPT_CAP,1024**2)
        with tempfile.TemporaryDirectory(dir='/private/tmp') as d:
            p=Path(d);(p/'small').write_bytes(b'1');self.assertGreaterEqual(R.footprint(p),1)
            self.assertEqual(R.publish_result(p,{'exit_code':0,'classification':'synthetic-control'}),0)
        with tempfile.TemporaryDirectory(dir='/private/tmp') as d:
            p=Path(d)
            with (p/'sparse').open('wb') as f:f.truncate(R.CAP+1)
            self.assertEqual(R.publish_result(p,{'exit_code':0,'classification':'synthetic-control'}),86)
            self.assertEqual(json.loads((p/'result.json').read_text())['classification'],'inconclusive')
    def test_hook_static_offline_unchanged_return(self):
        hook=Path('/private/tmp/keeper-binding-b1-hook.cjs').read_text()
        for token in ['globalThis.fetch=fail','cp[name]=fail','checks!==1','compiledOutput=reporting.outputJson','return result;','return either;','127.0.0.1','http2.connect=function']:
            self.assertIn(token,hook)
        self.assertNotIn('result.value=',hook)
    def test_wildcard_entry_is_quarantined(self):
        source=Path('/private/tmp/keeper-binding-b1.py').read_text()
        main=source[source.index('def main():'):]
        gate=main.index('if args.execute or args.supervise:')
        self.assertLess(gate,main.index('return supervise('))
        self.assertLess(gate,main.index('return outer('))
        self.assertIn('DISABLED: unexecuted wildcard-server B1 profile',main)
        with self.assertRaises(RuntimeError):R.outer({},'not-a-plan')
        with self.assertRaises(RuntimeError):R.supervise({},Path('/private/tmp/unused'),0)
    def test_loopback_helper_source_scope(self):
        source=Path('/private/tmp/KeeperBindingLoopbackServer.java').read_text()
        for token in ['InetAddress.getByAddress(new byte[] {127, 0, 0, 1})',
                      'new RpcServer(port)', 'public ServerBuilder<?> builder()',
                      'NettyServerBuilder.forAddress(new InetSocketAddress(LOOPBACK, port()))',
                      '.addService(ProtoReflectionService.newInstance())',
                      '.maxInboundMessageSize(1 << 30)', 'server.main(new String[0])']:
            self.assertIn(token,source)
        self.assertEqual(source.count('@Override'),1)
        for token in ['forPort(', 'super.builder(', ' void services(', ' void run(', 'setSecurityManager', 'ProcessBuilder']:
            self.assertNotIn(token,source)
        # Lexical controls only. javac and compiled-class/API review are separate pending gates.
if __name__=='__main__':unittest.main(verbosity=2)
