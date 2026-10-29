"""Pure B1 receipt/ITF validators; no subprocess or filesystem mutation."""
import copy, hashlib, json, re
from collections import Counter
MODEL_SHA = 'eeb5060fff21a8b9960bb13bf612d030792d3d323e4abe680021f61ae02612e3'
GOAL = 'not(s.ds[0].phase == 3 and s.ds[1].phase == 3)'
VARS = {'s', 'before', 'saved', 'roots', 'originalRoots'}
def need(ok, message):
    if not ok: raise ValueError(message)
def strict(raw):
    def pairs(xs):
        d = {}
        for k, v in xs: need(k not in d, 'duplicate JSON key'); d[k] = v
        return d
    def bad(x): raise ValueError('nonfinite JSON')
    return json.loads(raw, object_pairs_hook=pairs, parse_constant=bad)
def same(a, b): return json.dumps(a, sort_keys=True, separators=(',', ':')) == json.dumps(b, sort_keys=True, separators=(',', ':'))
def integer(n, expected=None): return type(n) is int and (expected is None or n == expected)
def digest(raw): return hashlib.sha256(raw).hexdigest()
E = dict(kind=0, caller=0, root=0, ticket=0, epoch=0, shares=0, basis=0, receipt=0)
D = dict(exists=False, root=0, shares=0, basis=0, phase=0, ticket=0, epoch=0, start=E, terminal=E)
T = dict(state=0, shares=0, basis=0, receipt=0)
F = dict(id=0, operation=0, epoch=0, count=0, balance=0, supply=0, receipts=0)
EMPTY = dict(ds=[D,D], ts=[T,T], entered=False, hasActive=False, active=0, epoch=0, count=0,
             childActive=0, balance=4, supply=4, flight=F)
def initial(roots): return copy.deepcopy(dict(s=EMPTY, before=EMPTY, saved=EMPTY, roots=roots, originalRoots=roots))
def ev(s, i, kind):
    d=s['ds'][i]
    return dict(kind=kind, caller=1, root=d['root'], ticket=d['ticket'], epoch=d['epoch'],
                shares=d['shares'], basis=d['basis'], receipt=s['ts'][d['ticket']-1]['receipt'])
def successor(v, after, begin=False):
    return dict(s=after, before=copy.deepcopy(v['s']), saved=copy.deepcopy(v['s'] if begin else v['saved']),
                roots=copy.deepcopy(v['roots']), originalRoots=copy.deepcopy(v['originalRoots']))
def candidates(v):
    """Only the seven non-stuttering actions possible in a shortest two-execution14 path."""
    s=v['s']; f=s['flight']
    for i in range(2):
        d=s['ds'][i]; ticket=d['ticket']; t=s['ts'][ticket-1] if ticket in (1,2) else T
        matches=ticket in (1,2) and t['shares']==d['shares'] and t['basis']==d['basis']
        active=d['exists'] and d['phase']==2 and s['hasActive'] and s['active']==i
        if not s['entered'] and not d['exists']:
            for shares in (1,2):
                for basis in (0,1,2):
                    n=copy.deepcopy(s); n['ds'][i]=copy.deepcopy(dict(D, exists=True,root=v['roots'][i],shares=shares,basis=basis,phase=1))
                    yield 'Admit', successor(v,n)
        if not s['entered'] and d['exists'] and d['phase']==1 and not s['hasActive'] and s['childActive']==0:
            n=copy.deepcopy(s); n.update(entered=True,flight=dict(F,id=i,operation=1,epoch=s['epoch'],count=s['count'],balance=s['balance'],supply=s['supply']))
            yield 'BeginStart', successor(v,n,True)
        child=s['childActive']
        if s['entered'] and f['id']==i and f['operation']==1 and child==f['count']+1 and s['count']==child and child in (1,2) and s['epoch']==f['epoch']+1 and f['balance']>=d['shares'] and f['supply']>=d['shares'] and s['balance']==f['balance']-d['shares'] and s['supply']==f['supply']-d['shares']:
            ct=s['ts'][child-1]
            if ct['shares']==d['shares'] and ct['basis']==d['basis'] and ct['state']==1 and ct['receipt']==0:
                n=copy.deepcopy(s); n['ds'][i].update(phase=2,ticket=child,epoch=s['epoch']); n['ds'][i]['start']=ev(n,i,1)
                n.update(entered=False,flight=copy.deepcopy(F),hasActive=True,active=i)
                yield 'CompleteStart', successor(v,n)
        if not s['entered'] and active and matches and t['state']==1 and t['receipt']==0 and s['childActive']==ticket and s['epoch']==d['epoch']:
            n=copy.deepcopy(s); n.update(entered=True,flight=dict(F,id=i,operation=2,epoch=s['epoch'],count=s['count'],receipts=0))
            yield 'BeginFinalize', successor(v,n,True)
        if s['entered'] and f['id']==i and f['operation']==2 and active and matches and s['childActive']==0 and s['epoch']==d['epoch'] and t['state']==2 and s['count']==f['count'] and t['receipt']>=f['receipts']:
            n=copy.deepcopy(s); n['ds'][i].update(phase=3,terminal=ev(s,i,2)); n.update(entered=False,flight=copy.deepcopy(F),hasActive=False)
            yield 'CompleteFinalize', successor(v,n)
    d=s['ds'][f['id']]
    if s['entered'] and f['operation']==1 and s['count']==f['count'] and s['childActive']==0 and s['count']<2 and s['balance']>=d['shares'] and s['supply']>=d['shares']:
        n=copy.deepcopy(s); n.update(count=s['count']+1,epoch=s['epoch']+1,childActive=s['count']+1,balance=s['balance']-d['shares'],supply=s['supply']-d['shares'])
        n['ts'][s['count']]=dict(state=1,shares=d['shares'],basis=d['basis'],receipt=0)
        yield 'NativeStart', successor(v,n)
    ticket=d['ticket']; t=s['ts'][ticket-1] if ticket in (1,2) else T
    if s['entered'] and f['operation']==2 and s['childActive']==ticket and t['state']==1:
        for receipt in (0,1,2):
            n=copy.deepcopy(s); n['childActive']=0; n['ts'][ticket-1].update(state=2,receipt=receipt)
            yield 'NativeFinalize', successor(v,n)
def decode(x):
    if type(x) in (bool,str,int): return x
    need(type(x) in (dict,list), 'unsupported ITF scalar')
    if type(x) is list: return [decode(y) for y in x]
    if '#bigint' in x:
        need(set(x)=={'#bigint'} and type(x['#bigint']) is str and re.fullmatch(r'0|[1-9][0-9]*',x['#bigint']), 'bad ITF integer')
        return int(x['#bigint'])
    need(all(type(k) is str and not k.startswith('#') for k in x), 'unsupported ITF wrapper')
    return {k:decode(v) for k,v in x.items()}
def trace_check(itf):
    need(type(itf) is dict and type(itf.get('vars')) is list and all(type(x) is str for x in itf['vars']) and len(itf['vars'])==5 and set(itf['vars'])==VARS, 'ITF variable map')
    states=itf.get('states'); need(type(states) is list and len(states)==15, 'B1 requires fifteen states')
    vs=[]
    for i,raw in enumerate(states):
        need(type(raw) is dict and set(raw)-{'#meta'}==VARS, 'ITF state shape')
        if '#meta' in raw:
            meta=raw['#meta']; need(type(meta) is dict, 'ITF metadata shape')
            if 'index' in meta: need(integer(meta['index'],i), 'ITF index mismatch')
        vs.append(decode({k:raw[k] for k in VARS}))
    roots=vs[0]['roots']; need(type(roots) is list and len(roots)==2 and all(integer(r) and r in (0,1) for r in roots), 'root domain')
    need(same(vs[0],initial(roots)), 'wrong init')
    actions=[]
    for i,(before,after) in enumerate(zip(vs,vs[1:])):
        need(not all(d['phase']==3 for d in before['s']['ds']), 'target reached too early')
        hits=[label for label,value in candidates(before) if same(value,after)]
        need(len(hits)==1, 'unmatched/ambiguous transition '+str(i)); actions+=hits
    need(Counter(actions)==Counter({k:2 for k in ['Admit','BeginStart','NativeStart','CompleteStart','BeginFinalize','NativeFinalize','CompleteFinalize']}), 'not two complete executions')
    end=vs[-1]['s']; need(all(d['phase']==3 for d in end['ds']) and {d['ticket'] for d in end['ds']}=={1,2} and end['count']==end['epoch']==2 and end['childActive']==0 and end['hasActive'] is False and end['entered'] is False, 'wrong target')
    for state in vs:
        s=state['s']; retired=sum(t['shares'] for t in s['ts'])
        need(integer(s['balance']) and integer(s['supply']) and s['balance']>=0 and s['supply']>=0 and s['balance']+retired==s['supply']+retired==4, 'share conservation')
    return {'transitions':14,'actions':actions,'root_collision':roots[0]==roots[1],'target':'both-executed','scope':'source-projection reachability only; not safety'}
def clean_ir(x):
    if type(x) is list: return [clean_ir(y) for y in x]
    if type(x) is dict:
        if set(x)=={'#bigint'}: return decode(x)
        return {k:clean_ir(v) for k,v in x.items() if k not in ('id','typeAnnotation','depth')}
    return x
def app(op,*xs): return dict(kind='app',opcode=op,args=list(xs))
def atom(kind,value): return dict(kind=kind,**{('name' if kind=='name' else 'value'):value})
def goal_ir():
    phase=lambda i:app('field',app('nth',app('field',atom('name','s'),atom('str','ds')),atom('int',i)),atom('str','phase'))
    return app('and',app('not',app('and',app('eq',phase(0),atom('int',3)),app('eq',phase(1),atom('int',3)))))
def request_check(record,baseline,expected_source):
    need(type(record) is dict and record.get('type')=='request' and record.get('source_sha256')==expected_source==MODEL_SHA, 'request source binding')
    before=record.get('before_compile'); need(type(before) is dict and same(clean_ir(before.get('modules')),clean_ir(baseline['modules'])), 'typed input differs from positive source baseline')
    cfg=record.get('config');need(type(cfg) is dict and type(cfg.get('input')) is dict and type(cfg['input'].get('source')) is dict and type(cfg.get('checker')) is dict,'CHECK object shape')
    src=cfg['input']['source']; c=cfg['checker']
    need(src.get('type')=='string' and src.get('format')=='qnt' and type(src.get('content')) is str, 'CHECK input shape')
    need(type(record.get('compiled_output')) is str and src['content']==record['compiled_output'], 'CHECK differs from independently captured compile return')
    need(integer(c.get('length'),14) and c.get('init')=='q::init' and c.get('next')=='q::step' and same(c.get('inv'),['q::inv']) and c.get('tuning',{}).get('search.simulation')=='false' and c.get('temporal-props') in (None,[]), 'CHECK configuration differs')
    parsed=strict(src['content']); need(parsed.get('stage')=='compiling' and len(parsed.get('modules',[]))==1, 'compiled input stage/modules')
    module=parsed['modules'][0]; need(module.get('name')=='keeper_scheduled_work_binding', 'compiled module identity')
    ds=module['declarations']; names=[d.get('name') for d in ds]; need(len(names)==len(set(names)), 'duplicate compiled declarations')
    by={d['name']:d for d in ds}
    for wrapper,target in [('q::init','init'),('q::step','step')]: need(same(clean_ir(by[wrapper]['expr']),atom('name',target)), 'wrong '+wrapper)
    need(same(clean_ir(by['q::inv']['expr']),goal_ir()), 'wrong actual invariant AST')
    return digest(src['content'].encode())
def receipt_check(cli,exit_code,rpc,itf,baseline,source_sha):
    need(type(cli) is dict and integer(exit_code,1) and cli.get('stage')=='verifying' and cli.get('status')=='violation' and same(cli.get('errors'),[]) and type(cli.get('trace')) is list and len(cli['trace'])==15, 'not an expected typed CEX')
    need(type(rpc) is list and len(rpc)==2 and all(type(r) is dict for r in rpc) and rpc[1].get('type')=='response' and rpc[1].get('isRight') is False, 'CHECK response shape')
    compiled_sha=request_check(rpc[0],baseline,source_sha); value=rpc[1].get('value')
    need(type(value) is dict and value.get('explanation')=='found a counterexample' and same(value.get('errors'),[]) and type(value.get('traces')) is list and len(value['traces'])==1 and same(value['traces'][0],itf), 'trace/response binding or deadlock')
    out=trace_check(itf); out['compiled_request_sha256']=compiled_sha; return out
