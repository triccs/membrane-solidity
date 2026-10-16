#!/usr/bin/env python3
"""Require equal committed non-code state; expose every runtime-code difference for parent review."""
from pathlib import Path
import hashlib, json
ROOT=Path(__file__).resolve().parent
report={}
for fixture in ['real','unit']:
    projects=[ROOT/'projects'/v/'exports' for v in ['original','candidate']]
    a,b=[json.loads((p/f'{fixture}-genesis.json').read_text()) for p in projects]
    ma,mb=[json.loads((p/f'{fixture}-meta.json').read_text()) for p in projects]
    assert ma==mb, f'{fixture}: address/time/fixture metadata differ; stop for review'
    assert {k:v for k,v in a.items() if k!='alloc'}=={k:v for k,v in b.items() if k!='alloc'}
    assert a['alloc'].keys()==b['alloc'].keys(), f'{fixture}: account set differs'
    code_differences=[]
    for address in a['alloc']:
        x,y=a['alloc'][address],b['alloc'][address]
        assert {k:v for k,v in x.items() if k!='code'}=={k:v for k,v in y.items() if k!='code'}, f'{fixture}: storage/balance/nonce differs at {address}'
        if x.get('code','0x')!=y.get('code','0x'):
            code_differences.append({'address':address,
                'original_code_sha256':hashlib.sha256(bytes.fromhex(x.get('code','0x')[2:])).hexdigest(),
                'candidate_code_sha256':hashlib.sha256(bytes.fromhex(y.get('code','0x')[2:])).hexdigest()})
    assert code_differences, 'expected candidate code delta absent'
    report[fixture]={'identical_account_set_metadata_storage_balances_nonces':True,
                     'code_differences_requiring_parent_review':code_differences,
                     'genesis_sha256':{v:hashlib.sha256((p/f'{fixture}-genesis.json').read_bytes()).hexdigest()
                         for v,p in zip(['original','candidate'],projects)}}
(ROOT/'COMMITTED_PRESTATE_REVIEW.json').write_text(json.dumps(report,indent=2)+'\n')
print('Non-code prestate equal. Parent must inspect all runtime code differences before local measurements.')
