import importlib.util,json,hashlib,os,pathlib,time
P=pathlib.Path
root=P('/private/tmp/carry-kswb-semantic-adapter-prep-20261030-f20dcaab')
s=importlib.util.spec_from_file_location('parent_pilot',root/'native_pilot.py');a=importlib.util.module_from_spec(s);s.loader.exec_module(a)
b=a.load_base();p=a.pinned_json(a.PLAN,a.PLAN_SHA);pins,_=b.dependencies()
g=b.loadpin(P(pins['guard']['path']),b.PIN_SHAS['guard'],'parent_guard')
manifest=a.pinned_json(a.MANIFEST,'f93c6dc6e2cb23742325fbef326bd0abf1001fad2635963668876ea011e2be9e')
base_expected={k:v['sha256'] for k,v in p['files'].items()};reports=[]
cases=[('M02','0e0852ac941747bba569cf0a8f44f0ee','e92f3da2083d310bed6c8b84f68ddb1deb9729e5b8dbecbdf06068fd417c2f06',15),('M03','c6213faebfa647e28e28a6e250873bff','57935c797bf4fbd075fabc4350bfc1aae4a7a9c1618872763b445d2697e09a09',24),('M04','c015f1f07be24188813db055a50856ec','e662b1d540d6c765eec343cd11838e3efc049e9b879bcad82db80de273473932',30)]
for name,rid,rsha,nfails in cases:
 t=time.monotonic();run=P('/private/tmp')/('carry-kswb-one-mutant-'+rid);receipt=run/'result.json';r=a.pinned_json(receipt,rsha)
 spec=json.loads((root/(name+'_CASE_PROPOSAL.json')).read_bytes());assert r['case']==spec
 variant=next(v for v in manifest['variants'] if v['id']==spec['variant_id']);q,expected=a.mutation(p,manifest,variant)
 assert expected==spec['expected_input_map'] and len(expected)==1250
 assert [k for k in expected if expected[k]!=base_expected[k]]==[a.TARGET]
 assert b.verify_plan(p,g)==base_expected==r['origins_before_sha256']==r['origins_after_sha256']
 assert g.inspect(run/'project',expected,True)==r['copied_before_sha256']==r['copied_after_sha256']
 parsed=a.parse_native((run/'forge-test.stdout').read_text(),p['expected_suite_tests'],b.ROOTS)
 assert parsed==r['selected_results'] and parsed['total']==38
 assert set(parsed['failures'])==set(spec['allowed_failures']) and len(parsed['failures'])==nfails
 assert a.classify(r['test_process_exit_code'],parsed,spec['allowed_failures'],spec['primary_detector'])==r['classification']=='candidate-kill-parent-review-required'
 assert type(r['exit_code']) is int and r['exit_code']==0 and r['test_process_exit_code']==1
 conf=json.loads((run/'config-diagnostic.stdout').read_bytes());compiled=b.verify_outputs(run/'project',q,conf,coverage=False,outdir=run/'native-out')
 assert b.identical(compiled,r['compiled_identity']) and len(compiled['selected_artifacts'])==8
 outputs=b.verify_native_outputs(run,r['native_outputs_before_finalization']);assert outputs==r['native_outputs_final'] and len(outputs)==73
 baseline=a.baseline(b,p,spec['baseline_receipt'],spec['baseline_sha256'],spec['baseline_acceptance'],spec['baseline_acceptance_sha256'],g)
 assert b.identical(baseline,r['baseline']) and b.identical(baseline,r['baseline_reauthenticated_final'])
 for phase in r['phases']:
  assert phase['started'] is True
  for suffix in ('stdout','stderr'):assert a.digest(run/(phase['label']+'.'+suffix))==phase[suffix+'_sha256']
  try:os.killpg(phase['process_group'],0)
  except ProcessLookupError:pass
  else:raise AssertionError('owned group remains')
 assert len(r['phases'])==4 and r['owned_groups_confirmed_gone'] is True and r['terminal_cancellation_cutoff_sealed'] is True and r['cancellation_signal_count']==0
 assert r['deadline_seconds']==600 and r['elapsed_seconds']<600 and r['peak_process_group_rss_bytes']<2*1024**3 and r['minimum_free_bytes']>=2*1024**3 and r['minimum_memory_free_percent']>=25
 assert not r['resource_abort'] and not r['timed_out']
 assert r['input_tool_hashes']==pins
 assert a.digest(root/'native_pilot.py')==spec['adapter_sha256']=='5a44416d01433fd94b0786e31fda0396e258c586feefd2ff854a55de38633d88'
 row={'case':name,'receipt':str(receipt),'receipt_sha256':rsha,'parent_verdict':'accepted-bounded-manual-detector-only','total':38,'pass':38-nfails,'predicted_fail':nfails,'exact_failure_set_and_reasons':True,'source_head':p['author_identity']['current_head'],'one_override_1250_inputs':True,'compiler_sources':len(p['compiler_sources']),'selected_artifacts':8,'outputs':73,'baseline_live_reauthenticated':True,'phase_log_hashes_match':True,'tool_pins_match':True,'groups_absent_now':True,'verification_seconds':time.monotonic()-t}
 reports.append(row);print(json.dumps(row),flush=True)
report={'scope':'Parent post-run reproof; no native compiler or solver rerun. Independent review tracked separately. Not a full mutation denominator or formal gate.','cases':reports,'canonical_target_sha256':a.digest(b.SOURCE/a.TARGET),'canonical_ledger_sha256':a.digest(b.SOURCE/'contracts/vaults/CuratorCarryLedger.sol')}
out=root/'PARENT_M02_M04_REVIEW.json';out.write_text(json.dumps(report,indent=2,sort_keys=True)+'\n');print(json.dumps({'parent_report':str(out),'sha256':a.digest(out)}))
