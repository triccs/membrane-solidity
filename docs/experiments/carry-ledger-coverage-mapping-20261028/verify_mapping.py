"""Read-only structural AST/LCOV reconciliation; no native tool execution."""
import argparse,collections,hashlib,json,re,tarfile
from pathlib import Path
ROOT=Path(__file__).resolve().parent
PACKET=ROOT.parent/'carry-ledger-boundary-validation-20261028'
ARCHIVE_SHA='d0385ce2a61d427e5b575359c94a8beeffd93882a47c4954d44e402cffcca95d'
RECEIPT_SHA='3e7e012cc7c2370c784fa76fe887f213d652994d1320632049cd204742a42986'
AST_SHA='7d9b684f587e35705806066ddb41d84b78fafd3cf75db1d3d3211b8026b1a165'
SOURCE_SHA='49d785b0ec4081db10e018ccf6824dd8907dc0881e2b65c9cc135adf57cc0c13'
SOURCE='contracts/vaults/CuratorCarryLedger.sol'
NATIVE='runs/native-candidate-e33a0fc880b8475f9998f5a2452cd304'
COVERAGE='runs/coverage-candidate-38c2a9255bc4452b9bd8797ca4b91b86'
CLASSES={'IfStatement','Conditional','ForStatement','WhileStatement','Return'}
def exact(x):return json.dumps(x,sort_keys=True,separators=(',',':'),allow_nan=False)
def sha(b):return hashlib.sha256(b).hexdigest()
def file_sha(p):
 with p.open('rb') as f:return hashlib.file_digest(f,'sha256').hexdigest()
def need(ok,msg):
 if not ok:raise ValueError(msg)
def read_inputs(packet=PACKET):
 manifest=json.loads((packet/'EVIDENCE_MANIFEST.json').read_bytes());archive=packet/'evidence.tar.gz'
 need(file_sha(archive)==ARCHIVE_SHA==manifest['archive']['sha256'],'published archive identity')
 selected=[NATIVE+'/project/out/build-info/b07c5b7d7ebbd9c3.json',COVERAGE+'/lcov.info',COVERAGE+'/result.json',COVERAGE+'/ledger-coverage.json']
 inventory={x['member']:x for x in manifest['members']};data={}
 with tarfile.open(archive,'r|gz') as tar:
  for m in tar:
   if m.name not in selected:continue
   need(m.isfile() and m.size<=32*1024**2,'selected regular/bound')
   b=tar.extractfile(m).read();need(len(b)==inventory[m.name]['bytes'] and sha(b)==inventory[m.name]['sha256'],'selected archive member hash');data[m.name]=b
 need(set(data)==set(selected),'selected input complete')
 need(sha(data[COVERAGE+'/result.json'])==RECEIPT_SHA,'coverage receipt pin')
 build=json.loads(data[selected[0]]);source=build['input']['sources'][SOURCE]['content'].encode();need(sha(source)==SOURCE_SHA,'candidate source pin')
 ast=build['output']['sources'][SOURCE]['ast'];ledger=[c for c in ast['nodes'] if c.get('nodeType')=='ContractDefinition' and c['name']=='CuratorCarryLedger'];need(len(ledger)==1,'unique Ledger contract')
 return data,build,source,ledger[0]
def parse_lcov(raw):
 sections=[s for s in raw.decode().split('end_of_record') if ('SF:'+SOURCE+'\n') in s];need(len(sections)==1,'unique exact source LCOV')
 lines={};branches=[];fn=[];fnda={};totals={}
 for line in sections[0].splitlines():
  if line.startswith('DA:'):
   n,h=map(int,line[3:].split(',')[:2]);need(n not in lines and h>=0,'duplicate/negative DA');lines[n]=h
  elif line.startswith('BRDA:'):
   n,block,arm,h=line[5:].split(',');key=(int(n),block,arm);need(not any(x['key']==list(key) for x in branches),'duplicate branch identity');branches.append({'key':list(key),'line':int(n),'block':block,'branch':arm,'hits':None if h=='-' else int(h),'raw':line})
  elif line.startswith('FN:'):
   ln,name=line[3:].split(',',1);fn.append({'line':int(ln),'name':name,'raw':line})
  elif line.startswith('FNDA:'):
   h,name=line[5:].split(',',1);need(name not in fnda,'duplicate FNDA');fnda[name]=int(h)
  elif line.split(':',1)[0] in ['LF','LH','BRF','BRH','FNF','FNH']:
   k,v=line.split(':');totals[k]=int(v)
 need(len(lines)==totals['LF'] and sum(h>0 for h in lines.values())==totals['LH'],'DA totals')
 need(len(branches)==totals['BRF'] and sum((x['hits'] or 0)>0 for x in branches)==totals['BRH'],'BR totals')
 return lines,branches,fn,fnda,totals
def walk(x):
 if isinstance(x,dict):
  if 'nodeType' in x:yield x
  for v in x.values():yield from walk(v)
 elif isinstance(x,list):
  for v in x:yield from walk(v)
def position(node,source):
 start,length,file_id=map(int,node['src'].split(':'));end=start+length
 need(0<=start<=end<=len(source),'AST span bound')
 return {'node_id':node['id'],'node_type':node['nodeType'],'src':node['src'],'start_byte':start,'end_byte':end,'start_line':source[:start].count(b'\n')+1,'end_line':source[:max(start,end-1)].count(b'\n')+1,'source_sha256':SOURCE_SHA,'span_sha256':sha(source[start:end])}
def analyze(data,build,source,ledger):
 need(sha(source)==SOURCE_SHA,'source identity');need(sha(exact(ledger).encode())==AST_SHA,'canonical AST identity')
 lines,branches,fn,fnda,totals=parse_lcov(data[COVERAGE+'/lcov.info']);allnodes=list(walk(ledger));obligations=[];function=[]
 for n in allnodes:
  typ=n['nodeType'];logical=typ=='BinaryOperation' and n.get('operator') in ['&&','||']
  if typ in CLASSES or logical:
   row=position(n,source);row['class']='LogicalBinary' if logical else typ
   if logical:row['operator']=n['operator']
   start=row['start_line'];end=row['end_line'];at=[x for x in branches if x['line']==start];inside=[x for x in branches if start<=x['line']<=end]
   row['emitted']={'DA_at_start':lines.get(start),'BRDA_at_start':at,'DA_within_span':[{'line':ln,'hits':h} for ln,h in lines.items() if start<=ln<=end],'BRDA_within_span':inside}
   row['classification']='MISSING_START_RECORD' if start not in lines and not at else 'LINE_ONLY_MAPPING_AMBIGUOUS'
   row['limitation']='LCOV lacks AST node/source-span identity; shared source lines and nested nodes are not independent edge matches.'
   obligations.append(row)
  if typ in ['FunctionDefinition','ModifierDefinition']:
   row=position(n,source);types=[x['typeDescriptions']['typeString'] for x in n.get('parameters',{}).get('parameters',[])];row.update(name=n['name'],signature=n['name']+'('+','.join(types)+')',kind=n.get('kind',typ),visibility=n.get('visibility'),body_src=n.get('body',{}).get('src'),function_selector=n.get('functionSelector'))
   matches=[x for x in fn if x['name']=='CuratorCarryLedger.'+n['name'] and row['start_line']<=x['line']<=row['end_line']]
   row['FN_candidates']=matches;row['FNDA_raw_unvalidated']=fnda.get('CuratorCarryLedger.'+n['name']);row['classification']='UNIQUE_NAME_AND_SPAN_BINDING' if len(matches)==1 else 'MISSING_OR_AMBIGUOUS_FUNCTION_BINDING';row['limitation']='FN omits overload signature; unique declaration resolves this source only. FNDA is not validated invocation coverage.';function.append(row)
 need(len(function)==55 and sum(x['node_type']=='ModifierDefinition' for x in function)==2,'53 function+2 modifier declarations')
 need(all(x['classification']=='UNIQUE_NAME_AND_SPAN_BINDING' for x in function),'function name/span match')
 need(len(fn)==55 and len(fnda)==55 and {x['name'] for x in fn}==set(fnda),'FN/FNDA identity sets')
 counts=dict(collections.Counter(x['class'] for x in obligations));zero=sorted(ln for ln,h in lines.items() if h==0);unhit=[x for x in branches if not x['hits']]
 need(zero==[429,443,498,614,711,824,828,839,935,962,973],'frozen zeroDA list');need(len(unhit)==10,'unhit branch list')
 evidence=[]
 def anomaly(label,zero_lines,positive_lines,reason):
  evidence.append({'label':label,'zero_DA':[{'line':x,'hits':lines[x]} for x in zero_lines],'positive_DA':[{'line':x,'hits':lines[x]} for x in positive_lines],'reason':reason,'adjudication':'COUNTER_CONTRADICTION_REQUIRES_PRODUCER_MAPPING; no waiver or reachability proof'})
 anomaly('binary_search_returns',[498,962,973],[495,496,960,971],'All three sole terminal returns show0 despite successful recorded calls. Frozen test firstRawObservationAfter assertions below.')
 anomaly('full_close_reset',[839],[840,841],'Reset call0 with following emit+return555; source branch has no alternative exit.')
 anomaly('consume_newest_reset',[935],[936],'Reset call0 with immediately following return48.')
 evidence.append({'label':'first_checkpoint_dispatch','zero_DA':[{'line':443,'hits':lines[443]}],'positive_DA':[{'line':444,'hits':lines[444]}],'reason':'Push444 is reachable for len>0 as well as len==0; its535 hits do not establish execution of the len==0 dispatch at443. Sequential source position is not control-flow domination.','adjudication':'ATTRIBUTION_QUESTION_ONLY_NO_COUNTER_CONTRADICTION','inference':'No execution-frequency or probe-correctness inference from this pair.'})
 evidence.append({'label':'decreasing_maturity_arm','BRDA_unhit':[x for x in unhit if x['line']==845],'positive_DA':[{'line':x,'hits':lines[x]} for x in [853,854,855,857]],'reason':'An unhit emitted branch record coexists with737 body hits; arm-to-true/false identity is not encoded here.','adjudication':'AMBIGUOUS_BRANCH_ATTRIBUTION; no automatic waiver'})
 tests=build['input']['sources']['test/CuratorCarryLedger.t.sol']['content'];testlines=tests.splitlines();assertions=[]
 for i,line in enumerate(testlines,1):
  if 'assertEq(ledger.firstRawObservationAfter(' in line or 'NotVault.selector' in line:assertions.append({'line':i,'text':line.strip(),'source_sha256':sha(tests.encode())})
 evidence.append({'label':'existing_success_and_auth_assertions','test_path':'test/CuratorCarryLedger.t.sol','assertions':assertions,'qualification':'Source assertions bound to selected successful65-test receipt; not new traces or validated per-function counts.'})
 iflines={x['start_line'] for x in obligations if x['class']=='IfStatement'};brlines={x['line'] for x in branches}
 return {'status':'STRUCTURAL_MAPPING_ONLY_GATE_OPEN','inputs':{'archive_sha256':ARCHIVE_SHA,'receipt_sha256':RECEIPT_SHA,'candidate_sha256':SOURCE_SHA,'compiler_buildinfo_sha256':sha(data[NATIVE+'/project/out/build-info/b07c5b7d7ebbd9c3.json']),'lcov_sha256':sha(data[COVERAGE+'/lcov.info']),'canonical_AST_sha256':sha(exact(ledger).encode())},'totals_raw':totals,'AST_classes':counts,'function_counts':{'implemented_functions':53,'modifiers':2},'if_start_line_reconciliation':{'AST_count':len(iflines),'emitted_source_line_count':len(brlines),'missing':sorted(iflines-brlines),'extra':sorted(brlines-iflines),'limitation':'Not edge/short-circuit/loop/ternary completeness'},'zero_DA':zero,'unhit_BRDA':unhit,'functions':function,'obligations':obligations,'counter_observations':evidence,'limits':['No compiler or native execution','AST from frozen ordinary42 build, LCOV from instrumented coverage; byte-bound same candidate source, not an instrumented AST','No executable-node denominator policy or unreachable proof accepted','No FNDA invocation claim or LCOV branch-arm truth attribution','No code/test change or gate closure']}
def main():
 p=argparse.ArgumentParser();p.add_argument('--write',action='store_true');p.add_argument('--packet',type=Path,default=PACKET);a=p.parse_args();data,build,source,ledger=read_inputs(a.packet);result=analyze(data,build,source,ledger);raw=(json.dumps(result,indent=2,allow_nan=False)+'\n').encode();target=ROOT/'AST_LCOV_MAPPING.json'
 if a.write:
  target.write_bytes(raw);(ROOT/'CANDIDATE_SOURCE.sol').write_bytes(source);(ROOT/'FROZEN_LEDGER_AST.json').write_text(exact(ledger)+'\n');(ROOT/'TEST_ASSERTIONS_SOURCE.sol').write_text(build['input']['sources']['test/CuratorCarryLedger.t.sol']['content']);(ROOT/'RAW_LCOV.info').write_bytes(data[COVERAGE+'/lcov.info']);(ROOT/'COVERAGE_RECEIPT.json').write_bytes(data[COVERAGE+'/result.json'])
 else:
  need(target.read_bytes()==raw,'mapping artifact differs from pinned archive reconstruction')
  for name,b in [('CANDIDATE_SOURCE.sol',source),('FROZEN_LEDGER_AST.json',(exact(ledger)+'\n').encode()),('TEST_ASSERTIONS_SOURCE.sol',build['input']['sources']['test/CuratorCarryLedger.t.sol']['content'].encode()),('RAW_LCOV.info',data[COVERAGE+'/lcov.info']),('COVERAGE_RECEIPT.json',data[COVERAGE+'/result.json'])]:need((ROOT/name).read_bytes()==b,'frozen evidence differs: '+name)
 print(json.dumps({'status':'PASS structural reconstruction only','mapping_sha256':sha(raw),'AST_classes':result['AST_classes'],'function_counts':result['function_counts'],'zeroDA':result['zero_DA'],'unhitBRDA':len(result['unhit_BRDA']),'gate':'OPEN'},indent=2))
if __name__=='__main__':main()
