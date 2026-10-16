from pathlib import Path
import subprocess,os,signal,time,shutil,json,hashlib,sys
ROOT=Path("/Users/EBmic/membrane-solidity/.claude/worktrees/cs3-stage5-source-conservation")
HERE=Path(__file__).resolve().parent
POS="specs/quint/solidity_lift/carry_full_close_maturity.qnt"
NEG="specs/quint/solidity_lift/carry_full_close_maturity_negative.qnt"
PINS={POS:"df5390fc1138d1f21db7ead08f9403b1e15ba9ff1c9944730f1d101da295993b",NEG:"f9dd4bb0caf323cef3d846e94ec9fd66594ebaede068a1adb4921f5421242e42"}
phase=sys.argv[1]
negative=phase.startswith("negative-")
if phase=="typecheck-positive":args=["typecheck",POS]
elif phase=="typecheck-negative":args=["typecheck",NEG]
elif phase=="positive":args=["test",POS,"--backend=typescript","--seed=1475","--max-samples=1"]
elif phase=="simulation":args=["run",POS,"--backend=typescript","--invariant=safety","--max-samples=20000","--max-steps=20","--seed=1475"]
elif negative:
 name=phase[len("negative-"):]
 assert name in ("badBaseCounterexample","badPrefixCounterexample","badResetBackingCounterexample","badEventCounterexample","badGraceCounterexample")
 args=["test",NEG,"--backend=typescript","--seed=1475","--max-samples=1","--match="+name]
else:raise ValueError(phase)
for rel,h in PINS.items():assert hashlib.sha256((ROOT/rel).read_bytes()).hexdigest()==h,rel
GUARD=1610612736;free=shutil.disk_usage("/System/Volumes/Data").free
assert free>=GUARD,("disk_guard_preflight",free)
log=HERE/(phase+".log");result=HERE/(phase+".json");assert not log.exists() and not result.exists()
cmd=["/opt/homebrew/bin/quint"]+args
env=os.environ.copy();env["NODE_OPTIONS"]="--max-old-space-size=128"
start=time.time();minimum=free;aborted=False
print(json.dumps({"started":phase,"command":cmd,"node_heap_mib":128}),flush=True)
with log.open("x") as f:
 proc=subprocess.Popen(cmd,cwd=ROOT,env=env,stdout=f,stderr=subprocess.STDOUT,start_new_session=True)
 while proc.poll() is None:
  minimum=min(minimum,shutil.disk_usage("/System/Volumes/Data").free)
  if minimum<GUARD:
   aborted=True;os.killpg(proc.pid,signal.SIGTERM)
   try:proc.wait(timeout=5)
   except subprocess.TimeoutExpired:os.killpg(proc.pid,signal.SIGKILL);proc.wait()
   break
  time.sleep(.2)
code=86 if aborted else proc.returncode
for rel,h in PINS.items():assert hashlib.sha256((ROOT/rel).read_bytes()).hexdigest()==h,rel
report={"phase":phase,"command":cmd,"exit_code":code,"negative_control_expected_nonzero":negative,"disk_guard_abort":aborted,"minimum_free_bytes":minimum,"elapsed_seconds":time.time()-start,"source_pins":PINS,"log_sha256":hashlib.sha256(log.read_bytes()).hexdigest(),"node_heap_mib":128}
result.write_text(json.dumps(report,indent=2)+"\n");print(json.dumps(report),flush=True)
sys.exit(code)
