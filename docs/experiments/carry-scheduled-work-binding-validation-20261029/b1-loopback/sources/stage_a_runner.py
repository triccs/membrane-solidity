#!/usr/bin/env python3
"""Prepared only. Execute the frozen Stage A plan under the existing guard."""
import argparse, fcntl, hashlib, importlib.util, json, os, re, shlex, shutil, sys, time, uuid
from pathlib import Path
sys.dont_write_bytecode = True
PLAN = Path('/private/tmp/keeper-binding-quint-stage-a-plan.json')
MODEL_SHA = 'eeb5060fff21a8b9960bb13bf612d030792d3d323e4abe680021f61ae02612e3'
GUARD_SHA = '07915a155e307eb47fa796264f52ee8f35d490f156832fad150eeae293a37b89'
HELPER_SHA = '68dd3b6f654615563dc3c9c113ca6354340766ef1caf9192898e88bc6cc7a9de'
def need(value, why):
    if not value: raise ValueError(why)
def sha(path):
    h = hashlib.sha256()
    with Path(path).open('rb') as f:
        for block in iter(lambda: f.read(65536), b''): h.update(block)
    return h.hexdigest()
def package_identity(root):
    h = hashlib.sha256(); count = size = 0
    for path in sorted(Path(root).rglob('*')):
        need(not(path.is_symlink() and path.is_dir()), 'unreviewed package directory symlink')
        if path.is_file():
            item = [str(path.relative_to(root)), str(path.resolve()), path.stat().st_size, sha(path)]
            h.update(json.dumps(item, separators=(',', ':')).encode() + b'\n')
            count += 1; size += path.stat().st_size
    return dict(root=str(root), sha256=h.hexdigest(), files=count, bytes=size)
def verify(p):
    for name, item in p['pins'].items():
        path = Path(item['path'])
        need(path.is_file() and str(path.resolve()) == item['resolved'] and
             path.stat().st_size == item['bytes'] and sha(path) == item['sha256'], 'pin changed: ' + name)
    need(p['pins']['model']['sha256'] == MODEL_SHA and
         p['pins']['guard']['sha256'] == GUARD_SHA and
         p['pins']['helper']['sha256'] == HELPER_SHA, 'wrong reviewed identities')
    need(package_identity(p['package']['root']) == p['package'], 'installed package tree changed')
    text = Path(p['pins']['model']['path']).read_text()
    names = re.findall(r'^\s*run\s+(\w+Test)\s*=', text, re.M)
    need(names == p['tests'] and len(names) == len(set(names)) == 18, 'directed inventory changed')
    return {name: item['sha256'] for name, item in p['pins'].items()}
def load(item, name):
    spec = importlib.util.spec_from_file_location(name, item['path'])
    module = importlib.util.module_from_spec(spec); spec.loader.exec_module(module); return module
def strict_json(raw):
    def pairs(items):
        result = {}
        for key, value in items:
            need(key not in result, 'duplicate JSON key: ' + key); result[key] = value
        return result
    def constant(value): raise ValueError('nonfinite JSON constant: ' + value)
    return json.loads(raw, object_pairs_hook=pairs, parse_constant=constant)
def read_json(path): return strict_json(Path(path).read_text())
def integer(value, expected): return type(value) is int and value == expected
def names(value): return type(value) is list and all(type(name) is str for name in value)
def command_rows(raw):
    result = {}
    for line in raw.splitlines():
        parts = line.strip().split(None, 2)
        need(len(parts) == 3 and all(re.fullmatch(r'\d+', n) for n in parts[:2]), 'unrecognized command-monitor row')
        pid, pgid = map(int, parts[:2]); need(pid not in result, 'duplicate command-monitor pid')
        result[pid] = {'pgid': pgid, 'command': parts[2]}
    return result
def additional_consumer(row, command, markers, jar, prelaunch=False, pgid=None):
    need(type(row) is dict and set(row) == {'pid', 'pgid', 'rss_bytes', 'executable'} and
         all(type(row.get(k)) is int and row[k] >= 0 for k in ('pid', 'pgid', 'rss_bytes')) and
         type(row.get('executable')) is str and bool(row['executable'].strip()) and
         type(command) is str and type(prelaunch) is bool and (pgid is None or type(pgid) is int), 'bad guard-row/classifier shape')
    if not prelaunch and row['pgid'] == pgid: return None
    executable = Path(row['executable']).name
    if executable == 'quint_evaluator': return 'dedicated-quint-evaluator'
    if executable == 'node':
        for label, path, directory in markers:
            suffix = r'(?=$|[^A-Za-z0-9_./-])' if not directory else r'(?=$|/|[^A-Za-z0-9_./-])'
            if re.search(r'(?<![A-Za-z0-9_./-])' + re.escape(path) + suffix, command): return label
    if executable == 'java':
        try: args = shlex.split(command)
        except ValueError: return None  # No argument identity claim from unparseable ps text.
        if any(arg == '-jar' and args[i+1:i+2] == [jar] for i, arg in enumerate(args)): return 'apalache-jar'
    return None
def validate(run, p, label):
    stage = read_json(run / (label + '.json'))
    need(type(stage) is dict and type(stage.get('errors')) is list and stage['errors'] == [],
         'missing/failed typed CLI outcome: ' + label)
    if label == 'typecheck':
        need(stage.get('stage') == 'typechecking', 'wrong typecheck stage'); return {'stage': 'typechecking'}
    records = [strict_json(line) for line in (run / (label + '.backend.jsonl')).read_text().splitlines()]
    need(all(type(r) is dict and type(r.get('request')) is dict and type(r.get('command')) is str and
             'error' in r and r['error'] is None and type(r.get('raw')) is str for r in records), 'backend record/error shape')
    values = [strict_json(r['raw']) for r in records]
    need(all(type(v) is dict for v in values), 'backend value must be object')
    if label == 'directed':
        need(stage.get('stage') == 'testing' and all(names(stage.get(k)) for k in ('passed', 'failed', 'ignored')) and
             stage['failed'] == [] and stage['ignored'] == [] and sorted(stage['passed']) == sorted(p['tests']),
             'missing/extra/failed/ignored CLI tests')
        need(len(values) == 18 and all(type(v.get('name')) is str for v in values) and
             {v['name'] for v in values} == set(p['tests']), 'not exactly eighteen backend results')
        need(all(r['command'] == 'test-from-stdin' and integer(r['request'].get('max_samples'), 100) and
                 type(r['request'].get('name')) is str and r['request']['name'] == v['name'] and
                 v.get('status') == 'passed' and type(v.get('nsamples')) is int and v['nsamples'] == 100 and
                 type(v.get('errors')) is list and v['errors'] == [] for r, v in zip(records, values)), 'directed name/sample/status mismatch')
        return {'actual_results': [{k: v[k] for k in ('name', 'status', 'nsamples')} for v in values]}
    need(stage.get('stage') == 'running' and stage.get('status') == 'ok' and len(values) == 1, 'wrong simulation stage')
    r, v = records[0], values[0]
    need(r['command'] == 'simulate-from-stdin' and integer(r['request'].get('nruns'), 10000) and
         integer(r['request'].get('nsteps'), 30) and integer(r['request'].get('nthreads'), 1), 'simulation request differs')
    need(v.get('status') == 'ok' and type(v.get('samples')) is int and v['samples'] == 10000 and
         type(v.get('errors')) is list and v['errors'] == [] and type(v.get('violatedInvariants')) is list and
         v['violatedInvariants'] == [], 'incomplete/failed typed backend simulation')
    counts = v.get('witnessingTraces')
    need(type(counts) is list and len(counts) == len(p['witnesses']) and
         all(type(n) is int and 0 <= n <= 10000 for n in counts), 'witness result shape differs')
    return {'status': v['status'], 'actual_samples': v['samples'], 'maximum_requested_steps': 30,
            'trace_statistics': v.get('traceStatistics'), 'witness_counts': dict(zip(p['witnesses'], counts)),
            'qualification': 'zero witness counts are not reachability evidence; simulation is not symbolic proof'}
def main():
    ap = argparse.ArgumentParser(description=__doc__); ap.add_argument('--execute', action='store_true')
    ap.add_argument('--plan-sha256'); ap.add_argument('--approved-reserve-mib', type=int)
    args = ap.parse_args(); p = read_json(PLAN)
    if not args.execute:
        print(json.dumps({'status': 'PREPARED-NOT-RUN', 'plan': str(PLAN), 'sha256': sha(PLAN)})); return 0
    need(args.plan_sha256 == sha(PLAN) and args.approved_reserve_mib == 64, 'explicit frozen-plan/reserve approval required')
    need(sha(p['pins']['guard']['path']) == GUARD_SHA and sha(p['pins']['helper']['path']) == HELPER_SHA, 'guard/helper changed')
    guard = load(p['pins']['guard'], 'quint_a_guard'); helper = load(p['pins']['helper'], 'quint_a_deadline')
    run = Path('/private/tmp') / ('keeper-binding-quint-stage-a-' + uuid.uuid4().hex); run.mkdir()
    report = dict(phases=[], classification='inconclusive', resource_abort=False, timed_out=False,
                  runner_sha256=sha(__file__), plan_sha256=sha(PLAN), deadline_seconds=600,
                  additional_reserve_bytes=64*1024**2, metadata=p, owned_groups_confirmed_gone=False)
    started = time.monotonic(); original_snapshot = guard.snapshot
    project = run / 'project'
    markers = [('quint-cli', p['pins']['cli']['path'], False), ('quint-package', p['package']['root'], True),
               ('stage-a-model', str(project/'keeper_scheduled_work_binding.qnt'), False),
               ('stage-a-hook', p['pins']['hook']['path'], False)]
    def review_snapshot(*a, **kw):
        rows = original_snapshot(*a, **kw); pgid = kw.get('pgid')
        candidates = [r for r in rows if Path(r['executable']).name in ('node', 'quint_evaluator', 'java') and
                      (kw.get('prelaunch', False) or r['pgid'] != pgid)]
        commands = {}
        if any(Path(r['executable']).name in ('node', 'java') for r in candidates):
            try: commands = command_rows(guard.probe([str(guard.PS), '-ww', '-axo', 'pid=,pgid=,args=']))
            except ValueError as exc: raise guard.ResourceAbort(str(exc)) from exc
            if os.getpid() not in commands: raise guard.ResourceAbort('command monitor omitted runner')
        for row in candidates:
            # A disappeared/changed-group process in the second snapshot is not attributed.
            match = commands.get(row['pid'])
            if Path(row['executable']).name != 'quint_evaluator' and (match is None or match['pgid'] != row['pgid']): continue
            reason = additional_consumer(row, match['command'] if match else '', markers,
                p['consumer_policy']['apalache_jar'], kw.get('prelaunch', False), pgid)
            if reason:
                safe = {'pid': row['pid'], 'pgid': row['pgid'], 'executable': row['executable'], 'reason': reason}
                report['additional_consumer_refusal'] = safe
                raise guard.ResourceAbort('visible competing model consumer pid=' + str(row['pid']) +
                    ' executable=' + Path(row['executable']).name + ' reason=' + reason)
        return rows
    guard.snapshot = helper.SampledDeadline(review_snapshot, started)
    cancellation = guard.CancellationGuard(report); code = 2
    with guard.GLOBAL_LOCK.open('a') as lock, cancellation:
        try:
            cancellation.install(); helper.install_interrupt(cancellation)
            fcntl.flock(lock.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
            guard.snapshot(report, prelaunch=True); cancellation.check()
            report['before_sha256'] = verify(p)
            need(str(Path(sys.executable).resolve()) == p['pins']['python']['resolved'], 'Python interpreter differs')
            need(int(guard.probe([str(guard.SYSCTL), '-n', 'hw.memsize']).strip()) == 8589934592, 'guard reviewed for 8GiB host')
            need(shutil.disk_usage(guard.DATA).free - p['pins']['model']['bytes'] >= guard.DISK_FLOOR + 64*1024**2,
                 'Stage A disk reserve unavailable (live floor unchanged)')
            project.mkdir(); (run / 'tmp').mkdir()
            model = project / 'keeper_scheduled_work_binding.qnt'
            with Path(p['pins']['model']['path']).open('rb') as src, model.open('xb') as dst: shutil.copyfileobj(src, dst)
            need(sha(model) == MODEL_SHA, 'copied source differs')
            env = {'HOME': '/Users/EBmic', 'PATH': '/usr/bin:/bin', 'QUINT_HOME': '/Users/EBmic/.quint',
                   'TMPDIR': str(run/'tmp'), 'NO_COLOR': '1', 'NODE_OPTIONS': '--max-old-space-size=256',
                   'STAGE_A_PLAN': str(PLAN), 'STAGE_A_RUNTIME_LOG': str(run/'runtime.jsonl')}
            node = [p['pins']['node']['path'], '--require', p['pins']['hook']['path'], p['pins']['cli']['path']]
            commands = [
                ('typecheck', ['typecheck', str(model)]),
                ('directed', ['test', str(model), '--backend=rust', '--match=Test$', '--seed=0x20261029', '--max-samples=100']),
                ('simulation', ['run', str(model), '--backend=rust', '--n-threads=1', '--invariant=safety',
                                '--seed=0x20261029', '--max-samples=10000', '--max-steps=30', '--witnesses', *p['witnesses']])]
            report['environment'] = env; report['validated'] = {}
            guard.write_json(run/'launch.json', report)
            for label, tail in commands:
                cancellation.check(); need(sha(PLAN) == args.plan_sha256 and sha(model) == MODEL_SHA, 'plan/copied source changed')
                command = node + tail + ['--out=' + str(run/(label+'.json'))]
                phase_env = dict(env, STAGE_A_BACKEND_LOG=str(run/(label+'.backend.jsonl')))
                result = guard.execute(command, project, phase_env, run, label, report, cancellation)
                need(type(result) is int and result == 0, 'nonzero/noninteger CLI exit: ' + label)
                report['validated'][label] = validate(run, p, label)
            runtime = [json.loads(line) for line in (run/'runtime.jsonl').read_text().splitlines()]
            need(len(runtime) == 3 and all(r.get('versions', {}).get('node') == '23.5.0' and
                 r.get('quint') == '0.32.0' and r.get('evaluatorMetadataVersion') == 'v0.6.0' and
                 str(Path(r['execPath']).resolve()) == p['pins']['node']['resolved'] for r in runtime), 'runtime version metadata differs')
            report['runtime_metadata'] = runtime
            report['classification'] = 'stage-a-measurements-complete-parent-review-required'; code = 0
            guard.snapshot(report, prelaunch=True); cancellation.check()
        except guard.Cancelled as exc:
            cancellation.defer(); code = 128 + exc.signum; report['error'] = str(exc)
        except BaseException as exc:
            code = 124 if isinstance(exc, helper.SymbolicTimeout) else (86 if isinstance(exc, guard.ResourceAbort) else 2)
            report.update(error=type(exc).__name__+': '+str(exc), timed_out=isinstance(exc, helper.SymbolicTimeout),
                          resource_abort=isinstance(exc, guard.ResourceAbort), classification='inconclusive')
        finally:
            try:
                report['after_sha256'] = verify(p)
                need(sha(PLAN) == args.plan_sha256, 'frozen plan changed')
                if project.exists(): need(sha(project/'keeper_scheduled_work_binding.qnt') == MODEL_SHA, 'copied source changed')
            except BaseException as exc:
                code = 2; report.update(identity_error=str(exc), classification='inconclusive')
            groups = []
            for phase in report['phases']:
                if phase.get('started'):
                    try: os.killpg(phase['process_group'], 0)
                    except ProcessLookupError: continue
                    except OSError: pass
                    groups.append(phase['process_group'])
            report['owned_groups_confirmed_gone'] = not groups
            pending = cancellation.pending if groups else cancellation.seal()
            if groups or pending is not None:
                code = 128 + pending if pending is not None else 2
                report.update(cleanup_unresolved_groups=groups, classification='inconclusive')
            if code != 0: report['classification'] = 'inconclusive'
            report.update(exit_code=code, elapsed_seconds=time.monotonic()-started,
                          terminal_cancellation_cutoff_sealed=cancellation.sealed,
                          cancellation_signal_count=cancellation.received_count, cancellation_signals=list(cancellation.received))
            report['evidence_sha256'] = {str(f.relative_to(run)): sha(f) for f in run.rglob('*') if f.is_file()}
            guard.write_json(run/'result.json', report)
    print(json.dumps({'result': str(run/'result.json'), 'exit_code': code})); return code
if __name__ == '__main__': sys.exit(main())
