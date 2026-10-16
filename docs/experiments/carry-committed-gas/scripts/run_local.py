#!/usr/bin/env python3
"""Parent-approved execution only. Starts owned localhost Anvil, never public RPC."""
from pathlib import Path
import argparse, hashlib, json, os, socket, subprocess, tempfile, time, urllib.request
ROOT = Path(__file__).resolve().parent
ANVIL = Path('/Users/EBmic/.foundry/bin/anvil')
def integer(x): return int(x, 0) if isinstance(x, str) else int(x)
def sha(p): return hashlib.sha256(p.read_bytes()).hexdigest()
def disk_guard():
    s = os.statvfs('/System/Volumes/Data')
    assert s.f_bavail * s.f_frsize > 1536 * 1024**2, 'disk guard below 1.5 GiB'
def persist_report(output, report):
    # Replace only complete JSON on the same filesystem; preserve primary evidence
    # before the optional, potentially large opcode-trace RPC/JSON parse.
    pending = None
    try:
        with tempfile.NamedTemporaryFile(mode="w", dir=output.parent, prefix=output.name+".",
                                         suffix=".tmp", delete=False) as handle:
            pending = Path(handle.name)
            json.dump(report, handle, indent=2); handle.write("\n")
            handle.flush(); os.fsync(handle.fileno())
        os.replace(pending, output)
    finally:
        if pending is not None and pending.exists(): pending.unlink()
def word(x):
    return (x.removeprefix('0x').lower().zfill(64) if isinstance(x,str) else f'{x:064x}')
def rpc(method, params=None, error_result=False):
    body=json.dumps({'jsonrpc':'2.0','id':1,'method':method,'params':params or []}).encode()
    request=urllib.request.Request(URL, data=body, headers={'Content-Type':'application/json'})
    with urllib.request.urlopen(request, timeout=120) as response: data=json.load(response)
    if 'error' in data:
        if error_result: return {'rpc_error':data['error']}
        raise RuntimeError(f'{method}: {data["error"]}')
    return data['result']
def calldata(signature, *args):
    # Ask this installed local node for Ethereum keccak; hashlib.sha3_256 is different.
    selector=rpc('web3_sha3', ['0x'+signature.encode().hex()])[2:10]
    return '0x'+selector+''.join(word(a) for a in args)
def call_uint(target, signature, *args):
    return integer(rpc('eth_call',[{'to':target,'data':calldata(signature,*args)},'latest']))
def maturity(target, timestamp):
    raw=rpc('eth_call',[{'to':target,'data':calldata('maturityStateAt(uint64)',timestamp)},'latest'])
    assert len(raw)==2+64*4,'unexpected maturity ABI'
    return [int(raw[2+i*64:2+(i+1)*64],16) for i in range(4)]
def trace_evidence(txhash, tx, receipt):
    try: trace=rpc('debug_traceTransaction',[txhash, {'disableMemory':True,'disableStack':True,'disableStorage':True}])
    except Exception as error: return {'available':False,'error':str(error)}
    logs=trace.get('structLogs',[])
    result={'available':True,'schema_keys':sorted(trace),
            'top_level_fields':{k:v for k,v in trace.items() if k!='structLogs'},
            'opcode_steps':len(logs), 'sstore_count':sum(s.get('op')=='SSTORE' for s in logs)}
    if not logs: return result
    depth=min(integer(s['depth']) for s in logs); root=[s for s in logs if integer(s['depth'])==depth]
    first,last=root[0],root[-1]
    result['root_entry']=first; result['root_exit']=last
    data=bytes.fromhex(tx['input'][2:]); intrinsic=21000+sum(4 if b==0 else 16 for b in data)
    entry_charge=integer(tx['gas'])-integer(first['gas'])
    result['computed_legacy_intrinsic']=intrinsic; result['observed_entry_charge']=entry_charge
    # Do not assign upstream semantics to trace.gas. Derive only when installed
    # opcode trace entry/exit observations validate this legacy transaction shape.
    if integer(tx.get('type','0x0'))!=0 or entry_charge!=intrinsic or first.get('pc')!=0:
        result['gross_derivation']='unavailable: entry/type/schema mismatch'; return result
    if last.get('op') not in ['RETURN','STOP'] or trace.get('failed',False):
        result['gross_derivation']='unavailable: root exit not successful RETURN/STOP'; return result
    gross=integer(tx['gas'])-integer(last['gas'])+integer(last['gasCost'])
    charged=integer(receipt['gasUsed']); difference=gross-charged
    if difference<0:
        result['gross_derivation']='unavailable: negative gross-minus-charged'; return result
    result.update({'gross_derivation':'validated installed root opcode entry/exit gas observations',
                   'gross_before_transaction_refund':gross,
                   'charged_receipt_gas':charged,
                   'observed_gross_minus_charged':difference,
                   'refund_counter_before_cap':'not inferred from upstream or gross-minus-charged'})
    return result
if __name__=='__main__':
    parser=argparse.ArgumentParser(); parser.add_argument('variant', choices=['original','candidate'])
    parser.add_argument('fixture', choices=['real','unit']); parser.add_argument('--port',type=int,default=18545)
    parser.add_argument('--receipts-only', action='store_true',
                        help='persist charged receipt/state evidence without optional opcode tracing')
    args=parser.parse_args(); assert 1024<args.port<65536
    URL=f'http://127.0.0.1:{args.port}'; disk_guard()
    with socket.socket() as probe:
        probe.bind(('127.0.0.1',args.port)) # Refuse an already occupied local port.
    pinned=json.loads((ROOT/'TOOL_MANIFEST.json').read_text())
    assert sha(ANVIL)==pinned['binaries']['anvil']['sha256'],'installed Anvil changed; re-review'
    # These are the first permitted binary introspection calls, at parent run time.
    version=subprocess.run([str(ANVIL),'--version'],capture_output=True,text=True,check=True)
    helptext=subprocess.run([str(ANVIL),'--help'],capture_output=True,text=True,check=True).stdout
    for flag in ['--init','--host','--port','--hardfork','--timestamp','--quiet']:
        assert flag in helptext, f'installed Anvil lacks {flag}; stop rather than improvise'
    project=ROOT/'projects'/args.variant; exports=project/'exports'
    assert (exports/'GENESIS_REVIEW.json').exists(),'parent genesis inspection must precede execution'
    meta=json.loads((exports/f'{args.fixture}-meta.json').read_text())
    genesis=exports/f'{args.fixture}-genesis.json'; sender=meta['sender']; amount=integer(meta['exposure'])
    prestate=json.loads((ROOT/'COMMITTED_PRESTATE_REVIEW.json').read_text())[args.fixture]
    assert sha(genesis)==prestate['genesis_sha256'][args.variant], 'reviewed genesis changed'
    approval=json.loads((ROOT/'LOCAL_RUN_APPROVAL.json').read_text())
    assert approval.get('prestate_review_sha256')==sha(ROOT/'COMMITTED_PRESTATE_REVIEW.json'), 'parent-reviewed fixture/code evidence required'
    assert approval.get('approved_for_local_execution_only') is True
    results_dir=ROOT/'results'; results_dir.mkdir(exist_ok=True)
    output=results_dir/f'{args.variant}-{args.fixture}.json'; assert not output.exists(),'preserve prior evidence'
    command=[str(ANVIL),'--host','127.0.0.1','--port',str(args.port),'--hardfork','prague',
             '--timestamp',str(integer(meta['timestamp'])),'--init',str(genesis),'--quiet']
    log_path=results_dir/f'{args.variant}-{args.fixture}-anvil.log'
    report={'variant':args.variant,'fixture':args.fixture,'command':command,'anvil_version_stdout':version.stdout,
            'anvil_version_stderr':version.stderr,'anvil_binary_sha256':sha(ANVIL),
            'genesis_sha256':sha(genesis),'metadata_sha256':sha(exports/f'{args.fixture}-meta.json'),
            'limits':'genesis-seeded state, not deployment evidence; unit EOA registry is not real protocol wiring',
            'receipts_only':args.receipts_only,'family_status':'in_progress',
            'expected_cases':['full','partial'] if args.fixture=='real' else ['full','partial','increase'],
            'cases':[]}
    with log_path.open('x') as log:
        process=subprocess.Popen(command,stdout=log,stderr=subprocess.STDOUT)
        try:
            for attempt in range(100):
                assert process.poll() is None,'Anvil exited; inspect owned log, no automatic bypass'
                try: client=rpc('web3_clientVersion'); break
                except Exception: time.sleep(.1)
            else: raise RuntimeError('owned local Anvil not ready')
            report['client_version']=client; assert integer(rpc('eth_chainId'))==31337
            assert rpc('eth_getCode',[sender,'latest']) in ['0x','0x0'],'EOA sender required; no EIP3607 bypass'
            rpc('anvil_impersonateAccount',[sender]) # unlocked local EOA only, never contract impersonation
            cases=['full','partial'] if args.fixture=='real' else ['full','partial','increase']
            for case in cases:
                disk_guard(); snapshot=rpc('evm_snapshot')
                try:
                    assert call_uint(meta['carry'],'liveExposure()')==amount,'committed prestate differs'
                    before_maturity=maturity(meta['carry'],integer(meta['timestamp']))
                    assert before_maturity==[amount,amount,0,amount], 'fixture is not fully mature committed state'
                    requested=amount if case=='full' else amount//2
                    next_exposure=0 if case=='full' else (amount//2 if case=='partial' else amount+amount//2)
                    before_native=integer(rpc('eth_getBalance',[sender,'latest']))
                    if args.fixture=='real':
                        assert call_uint(meta['registry'],'redemptionExposure(address)',meta['vault'])==amount
                        assert call_uint(meta['factory'],'isFactoryVault(address)',meta['vault'])==1
                        assert call_uint(meta['carry'],'vault()')==integer(meta['vault'])
                        before_paired=call_uint(meta['paired'],'balanceOf(address)',sender)
                        before_cdt=call_uint(meta['cdt'],'balanceOf(address)',sender)
                        data=calldata('route(address,address,uint256,uint256,uint256)',meta['engine'],sender,requested,0,32)
                    else:
                        assert call_uint(meta['carry'],'registry()')==integer(sender)
                        data=calldata('recordExposureCheckpoint(uint256,uint256)',amount,next_exposure)
                    rpc('evm_setNextBlockTimestamp',[integer(meta['timestamp'])+1])
                    gas_price=max(1_000_000_000,2*integer(rpc('eth_getBlockByNumber',['latest',False]).get('baseFeePerGas','0x0')))
                    submitted_tx={'from':sender,'to':meta['target'],'data':data,
                          'value':'0x0','gas':hex(3_000_000),'gasPrice':hex(gas_price),'type':'0x0'}
                    txhash=rpc('eth_sendTransaction',[submitted_tx])
                    receipt=None
                    for attempt in range(100):
                        receipt=rpc('eth_getTransactionReceipt',[txhash])
                        if receipt: break
                        time.sleep(.1)
                    if not receipt or integer(receipt['status'])!=1:
                        failed_case={'case':case,'transaction_hash':txhash,'receipt':receipt,
                            'submitted_transaction':submitted_tx,'transaction':None,
                            'failure':'measured transaction failed',
                            'trace_evidence':{'available':False,'reason':'failed transaction; no trace requested'}}
                        report['family_status']='failed'; report['cases'].append(failed_case)
                        persist_report(output,report)
                        try:
                            failed_case['transaction']=rpc('eth_getTransactionByHash',[txhash])
                        except Exception as error:
                            failed_case['transaction_lookup_error']=str(error)[:4096]
                        persist_report(output,report)
                        diagnostic={'method':'eth_call','transaction':submitted_tx,
                            'block':receipt.get('blockNumber','latest') if receipt else 'latest',
                            'limit_chars':4096,'observation':'not yet observed'}
                        failed_case['diagnostic_eth_call']=diagnostic
                        persist_report(output,report)
                        try:
                            result=rpc('eth_call',[submitted_tx,diagnostic['block']],error_result=True)
                            if isinstance(result,dict) and 'rpc_error' in result:
                                error=result['rpc_error']
                                diagnostic.update(observation='RPC error',
                                    error_string=str(error.get('message',''))[:4096],
                                    revert_data=json.dumps(error.get('data'))[:4096])
                            else:
                                diagnostic.update(observation='returned',return_data=str(result)[:4096])
                        except Exception as error:
                            diagnostic.update(observation='request error',error_string=str(error)[:4096])
                        persist_report(output,report)
                    assert receipt and integer(receipt['status'])==1,'measured transaction failed'
                    tx=rpc('eth_getTransactionByHash',[txhash]); after_native=integer(rpc('eth_getBalance',[sender,'latest']))
                    charged=integer(receipt['gasUsed']); effective=integer(receipt['effectiveGasPrice'])
                    assert before_native-after_native==charged*effective,'charged gas/native fee reconciliation failed'
                    assert call_uint(meta['carry'],'liveExposure()')==next_exposure,'post exposure mismatch'
                    after_maturity=maturity(meta['carry'],integer(meta['timestamp'])+1)
                    expected_maturity=([0,0,0,0] if case=='full' else
                        ([amount//2,amount//2,0,amount//2] if case=='partial' else
                         [amount+amount//2,amount,amount//2,amount]))
                    assert after_maturity==expected_maturity, 'post maturity mismatch'
                    case_result={'case':case,'transaction':tx,'receipt':receipt,'charged_gas':charged,
                        'maturity_before':before_maturity,'maturity_after':after_maturity,
                        'native_fee_paid':before_native-after_native,'effective_gas_price':effective,
                        'native_fee_equals_receipt_gas_times_price':True,'expected_exposure_after':next_exposure}
                    if args.fixture=='real':
                        after_paired=call_uint(meta['paired'],'balanceOf(address)',sender)
                        after_cdt=call_uint(meta['cdt'],'balanceOf(address)',sender)
                        assert after_paired-before_paired==requested,'physical paired payout mismatch'
                        assert before_cdt-after_cdt==requested,'CDT conservation/refund mismatch'
                        assert call_uint(meta['registry'],'redemptionExposure(address)',meta['vault'])==next_exposure
                        case_result.update({'paired_received':after_paired-before_paired,'cdt_spent':before_cdt-after_cdt})
                    case_result['trace_evidence']={'available':False,
                        'reason':'receipts-only requested' if args.receipts_only else 'optional trace not yet observed',
                        'gross_before_transaction_refund':'NOT_OBSERVED',
                        'refund_counter_before_cap':'NOT_OBSERVED'}
                    report['cases'].append(case_result)
                    persist_report(output,report)
                    if not args.receipts_only:
                        case_result['trace_evidence']=trace_evidence(txhash,tx,receipt)
                        persist_report(output,report)
                finally:
                    assert rpc('evm_revert',[snapshot]),'must restore same committed state before next case'
            rpc('anvil_stopImpersonatingAccount',[sender])
        finally:
            process.terminate()
            try: process.wait(timeout=10)
            except subprocess.TimeoutExpired: process.kill(); process.wait()
    assert [case['case'] for case in report['cases']]==report['expected_cases']
    report['family_status']='completed'
    persist_report(output,report)
    print(output)
