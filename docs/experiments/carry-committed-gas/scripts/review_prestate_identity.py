#!/usr/bin/env python3
"""Parent-only local file review. No approval marker, node, RPC or transaction."""
import hashlib, json, re, subprocess
from pathlib import Path
R = Path(__file__).resolve().parent
HEADER = bytes.fromhex('a2646970667358221220')
CV = '0x96d3f6c20eed2697647f543fe6c08bc2fbf39758'
DV = '0xd6bbde9174b1cdaa358d2cf4d57d1a9f7178fbff'
SOURCE = {'original':'0x71575aef717d520193ecd8e304cd168db47049aed5ae285935f02ce571e90366',
          'candidate':'0x8de7b3f95e8bb2dfdf85ef74780f66b20fdbf25d3837acf8d4f258717ad45f80'}
def sha(p): return hashlib.sha256(p.read_bytes()).hexdigest()
def unique_pairs(pairs):
    result={}
    for key,value in pairs:
        assert key not in result, 'duplicate JSON key'; result[key]=value
    return result
def load(p): return json.loads(p.read_text(),object_pairs_hook=unique_pairs)
def address(s):
    assert re.fullmatch(r'(0x)?[a-fA-F0-9]{40}',s), 'invalid address'
    return '0x'+s.removeprefix('0x').lower()
def normalized(raw):
    raw=raw.get('alloc',raw.get('allocs',raw)); result={}
    for a,v in raw.items():
        a=address(a); assert a not in result, 'normalized duplicate'; result[a]=v
    return result
def code(account): return bytes.fromhex(account.get('code','0x').removeprefix('0x'))
def body(c):
    assert len(c)>=53 and c[-53:-43]==HEADER and c[-2:]==b'\x00\x33', 'unexpected CBOR tail'
    return c[:-53]
def artifact(v,n): return load(R/'projects'/v/'out'/(n+'.sol')/(n+'.json'))
def runtime(a): return bytes.fromhex(a['deployedBytecode']['object'].removeprefix('0x'))
def clone_impl(c):
    assert len(c)==45 and c[:10].hex()=='363d3d373d3d3d363d73' and c[30:].hex()=='5af43d82803e903d91602b57fd5bf3'
    return '0x'+c[10:30].hex()
def ledger_check(v,alloc,meta):
    impl=clone_impl(code(alloc[address(meta['carry'])])); a=artifact(v,'CuratorCarryLedger')
    assert a['metadata']['sources']['contracts/vaults/CuratorCarryLedger.sol']['keccak256']==SOURCE[v]
    actual=bytearray(body(code(alloc[impl]))); compiled=bytearray(body(runtime(a)))
    refs=a['deployedBytecode']['immutableReferences']; assert len(refs)==1
    slots=next(iter(refs.values())); assert len(slots)==2
    for slot in slots:
        start,length=slot['start'],slot['length']; assert length==32 and start+length<=len(actual)
        assert actual[start:start+32]==bytes.fromhex(impl[2:]).rjust(32,b'\x00'), 'implementationSelf mismatch'
        assert compiled[start:start+32]==bytes(32), 'compiled immutable not zero'
        actual[start:start+32]=bytes(32)
    assert actual==compiled, 'exported Ledger executable differs beyond declared immutable words'
    return impl

def main():
    review_path=R/'COMMITTED_PRESTATE_REVIEW.json'; review=load(review_path)
    tools=load(R/'TOOL_MANIFEST.json')['binaries']['cast']; cast=Path(tools['path'])
    assert tools['sha256']=='f7373e6e34939415fe048560ecf275463ea891fec5a124a38958983f3955542d'
    assert sha(cast)==tools['sha256'], 'offline cast pin mismatch'
    data={}; classification=[]; genesis_hashes={}
    for fixture in ('real','unit'):
        for variant in ('original','candidate'):
            base=R/'projects'/variant/'exports'; meta=load(base/(fixture+'-meta.json'))
            genesis_path=base/(fixture+'-genesis.json'); genesis=load(genesis_path)
            alloc=normalized(load(base/(fixture+'-alloc.json'))); genalloc=normalized(genesis['alloc'])
            assert address(meta['harness']) not in alloc, 'known exports must omit harness'
            assert alloc==genalloc, 'raw alloc differs from genesis alloc'
            assert not code(alloc[address(meta['sender'])]), 'sender is not EOA'
            assert max(map(lambda a:len(code(a)),alloc.values()))<=24576, 'EIP-170 violation'
            for key in ('target','carry','factory')+(('registry','vault','engine','paired','cdt') if fixture=='real' else ()):
                assert code(alloc[address(meta[key])]), 'required code missing'
            assert sha(genesis_path)==review[fixture]['genesis_sha256'][variant], 'prestate genesis pin differs'
            impl=ledger_check(variant,alloc,meta); data[variant]=(alloc,meta,genesis,impl)
            genesis_hashes[fixture+'/'+variant]=sha(genesis_path)
        oa,om,og,oi=data['original']; ca,cm,cg,ci=data['candidate']
        assert om==cm and set(oa)==set(ca) and oi==ci, 'metadata/account/implementation identity differs'
        assert {k:v for k,v in og.items() if k!='alloc'}=={k:v for k,v in cg.items() if k!='alloc'}
        for addr in sorted(oa):
            assert {k:v for k,v in oa[addr].items() if k!='code'}=={k:v for k,v in ca[addr].items() if k!='code'}, 'non-code state differs'
            old,new=code(oa[addr]),code(ca[addr])
            if old==new: continue
            if addr==oi: kind='intended Ledger executable; variant artifact authenticated'
            elif fixture=='real' and addr==CV:
                x,y=bytearray(body(old)),bytearray(body(new)); assert len(x)==len(y)
                for variant,alloc,c in [('original',oa,x),('candidate',ca,y)]:
                    refs=artifact(variant,'CuratorVaultFactory')['deployedBytecode']['immutableReferences']
                    assert refs['64752']==[{'start':716,'length':32}], 'factory immutable declaration changed'
                    hashed=subprocess.run([str(cast),'keccak','0x'+code(alloc[oi]).hex()],check=True,capture_output=True,text=True).stdout.strip()
                    assert re.fullmatch(r'0x[0-9a-fA-F]{64}',hashed) and c[716:748]==bytes.fromhex(hashed[2:]), 'constructor Ledger codehash mismatch'
                    c[716:748]=bytes(32)
                assert x==y; kind='CV factory declared Ledger codehash immutable plus outer CBOR'
            elif fixture=='real' and addr==DV:
                x,y=bytearray(body(old)),bytearray(body(new)); assert len(x)==len(y)==7912
                assert x[7859:7869]==y[7859:7869]==HEADER and x[7910:7912]==y[7910:7912]==b'\x00\x33'
                x[7869:7901]=y[7869:7901]=bytes(32); assert x==y
                kind='DV factory embedded CBOR IPFS digest plus outer CBOR'
            else:
                assert body(old)==body(new), 'unknown executable difference at '+addr
                kind='outer CBOR only'
            classification.append({'fixture':fixture,'address':addr,'classification':kind,'original_code_sha256':hashlib.sha256(old).hexdigest(),'candidate_code_sha256':hashlib.sha256(new).hexdigest()})
    assert sum(x['fixture']=='real' for x in classification)==16 and sum(x['fixture']=='unit' for x in classification)==3
    added=[x for x in classification if x['fixture']=='real' and x['address']=='0x5991a2df15a8f6a256d3ec51e99254cd3fb576a9']
    assert len(added)==1 and added[0]['classification']=='outer CBOR only', 'new real account is not metadata-only'
    result={'prestate_review_sha256':sha(review_path),'genesis_sha256':genesis_hashes,'all_noncode_equal':True,'accounted_code_differences':classification,'approval_created':False,'rpc_or_node_used':False}
    target=R/'PARENT_PRESTATE_IDENTITY_REVIEW.json'; assert not target.exists(), 'refuse overwrite'
    target.write_text(json.dumps(result,indent=2)+'\n'); print(str(target))
if __name__=='__main__': main()
