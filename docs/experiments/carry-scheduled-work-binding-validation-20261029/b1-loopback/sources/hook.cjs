'use strict';
// One owned-server CHECK; record existing inputs/return unchanged. No child tools/downloads.
const fs=require('node:fs'), crypto=require('node:crypto'), path=require('node:path');
const p=JSON.parse(fs.readFileSync(process.env.B1_PLAN,'utf8')), run=process.env.B1_RUN;
const root=p.package.root, model=process.env.B1_MODEL, port=process.env.B1_PORT;
const goal='not(s.ds[0].phase == 3 and s.ds[1].phase == 3)';
const fail=()=>{throw new Error('B1 disallows downloads,child tools,unowned endpoint or changed request');};
if (!/^[1-9][0-9]{0,4}$/.test(port)||Number(port)>65535) fail();
const sourceSha=crypto.createHash('sha256').update(fs.readFileSync(model)).digest('hex');
if(sourceSha!==p.pins.model.sha256) fail();
const expected=[p.pins.cli.path,'verify',model,'--backend=apalache','--apalache-version=0.56.1',
  '--server-endpoint=127.0.0.1:'+port,'--max-steps=14','--invariant='+goal,
  '--out='+path.join(run,'client.json'),'--out-itf='+path.join(run,'cex.itf.json')];
if(JSON.stringify(process.argv.slice(1))!==JSON.stringify(expected)) fail();
globalThis.fetch=fail;
for(const name of ['http','https']) {const m=require('node:'+name);m.get=fail;m.request=fail;}
const http2=require('node:http2'), connectHttp2=http2.connect;
http2.connect=function(authority,...args){const u=new URL(String(authority));
  if(u.protocol!=='http:'||u.hostname!=='127.0.0.1'||u.port!==port)fail();
  return connectHttp2.call(this,authority,...args);};
const cp=require('node:child_process');
for(const name of ['spawn','spawnSync','exec','execSync','execFile','execFileSync','fork'])cp[name]=fail;
function append(name,value){const raw=JSON.stringify(value)+'\n', file=path.join(run,name);
  if(Buffer.byteLength(raw)>16*1024*1024||(fs.existsSync(file)?fs.statSync(file).size:0)+Buffer.byteLength(raw)>32*1024*1024)fail();
  fs.appendFileSync(file,raw);}
append('runtime.jsonl',{execPath:process.execPath,versions:process.versions,quint:require(root+'/package.json').version,sourceSha});
const commands=require(root+'/dist/src/cliCommands.js'), reporting=require(root+'/dist/src/cliReporting.js');
const compile=commands.compile;let beforeCompile, compiledOutput, checks=0;
commands.compile=async function(prev){beforeCompile=JSON.parse(reporting.outputJson(prev));
  append('before-compile.jsonl',beforeCompile);const result=await compile.call(this,prev);
  if(result.isRight()){compiledOutput=reporting.outputJson({...result.value,modules:[result.value.mainModule]});
    append('compiled.jsonl',{content:compiledOutput});}return result;};
const apalache=require(root+'/dist/src/apalache.js'), connect=apalache.connect;
apalache.connect=async function(endpoint,version,verbosity){
  if(endpoint.hostname!=='127.0.0.1'||endpoint.port!==Number(port)||version!=='0.56.1')fail();
  const either=await connect.call(this,endpoint,version,verbosity);
  if(either.isRight()){const connection=either.value, check=connection.check;
    connection.check=async function(config){if(++checks!==1||!beforeCompile)fail();
      if(!compiledOutput)fail();
      append('rpc.jsonl',{type:'request',source_sha256:sourceSha,before_compile:beforeCompile,compiled_output:compiledOutput,config});
      const result=await check.call(this,config);
      append('rpc.jsonl',{type:'response',isRight:result.isRight(),value:result.value});
      return result;};}
  return either;};
