"""Parent-owned, one-use supervision of four instrumented review controls."""
import ast
import fcntl
import hashlib
import importlib.util
import json
import os
import shutil
from pathlib import Path
import sys
import tempfile
import time

assert sys.flags.isolated and sys.flags.no_site and sys.dont_write_bytecode
prep = Path('/private/tmp/carry-proposal-native-review-20261030/preparation')
obs = Path('/private/tmp/carry-four-os-observer-preparation-20261030-v2')
spec = importlib.util.spec_from_file_location('four_os_parent_guard', prep / 'driver.py')
d = importlib.util.module_from_spec(spec)
spec.loader.exec_module(d)
b, a, g, h, x, pins = d.modules()
plan = d.fresh(b, g)
assert d.enc(plan) == d.enc(d.read(prep / 'FRESH_PLAN.json'))
dependency_bytes = (obs / 'dependencies.json').read_bytes()
dependency_records = json.loads(dependency_bytes)
for path, entry in dependency_records.items():
    raw = Path(path).read_bytes()
    assert len(raw) == entry['bytes'] and hashlib.sha256(raw).hexdigest() == entry['sha256']
assert hashlib.sha256((obs / 'observe.py').read_bytes()).hexdigest() == '3e883a263797ea88caaea37b9f2deee8ff6c438a3a108d4920db1a788e0b560b'
ast.parse((obs / 'observe.py').read_text())
assert not any((obs / name).exists() for name in ('trace.jsonl', 'unittest.raw', 'summary.json'))
run = Path(tempfile.mkdtemp(prefix='carry-four-os-parent-', dir='/private/tmp'))
names = ['test_total_deadline_stops_and_cleans', 'test_signal_cancellation_cleans',
         'test_sigint_cleans', 'test_dead_leader_descendant_visible_to_real_group_inventory']
record = {'scope': 'Four instrumented candidate cleanup controls only',
          'classification': 'inconclusive', 'phases': [], 'native_cases_run': 0,
          'deadline_seconds': 60, 'fixture_groups_observed': [],
          'observer_scheduling_confounded': True, 'whole_native_driver_proof': False,
          'parent_runner_sha256': hashlib.sha256(Path(__file__).read_bytes()).hexdigest()}
started = time.monotonic()
deadline = h.SampledDeadline(g.snapshot, started, 60)


def events(terminal=False):
    path = obs / 'trace.jsonl'
    if not path.exists():
        return []
    raw = path.read_bytes()
    assert len(raw) <= 640 * 1024, 'trace cap'
    if not terminal and raw and not raw.endswith(b'\n'):
        raw = raw.rsplit(b'\n', 1)[0] + b'\n' if b'\n' in raw else b''
    return [json.loads(line) for line in raw.splitlines() if line]


def monitor(*args, **kwargs):
    deadline.check()
    assert d.data_bytes(obs) <= 1024 ** 2, 'sampled observer data cap'
    assert d.data_bytes(obs) + d.data_bytes(run) <= 16 * 1024 ** 2, 'sampled combined data cap'
    assert d.data_bytes(obs) + d.data_bytes(run) <= 1024 ** 2, 'sampled diagnostic cap'
    rows = deadline(*args, **kwargs)
    groups = set(record['fixture_groups_observed'])
    for entry in events():
        if entry.get('event') == 'Popen.original' and entry.get('outcome') == 'returned':
            assert entry['test'] in names and entry['argv'][1] == '-c'
            assert isinstance(entry['pid'], int) and entry['pid'] > 0
            groups.add(entry['pid'])
    record['fixture_groups_observed'] = sorted(groups)
    if kwargs.get('pgid'):
        groups.add(kwargs['pgid'])
    rss = sum(row['rss_bytes'] for row in rows if row['pgid'] in groups)
    record['peak_combined_known_owned_rss_bytes'] = max(record.get('peak_combined_known_owned_rss_bytes', 0), rss)
    assert rss <= 2 * 1024 ** 3, 'combined known-owned group RSS exceeds 2GiB'
    deadline.check()
    return rows


g.snapshot = monitor
c = g.CancellationGuard(record)
code = 2
command = [pins['python']['path'], '-I', '-S', '-B', str(obs / 'observe.py'),
           '--real-group-liveness'] + ['Controls.' + name for name in names]

# Same reviewed publisher helpers; reserve below enforces this experiment's tighter caps.
need = d.need
receipt_bytes = d.receipt_bytes
bounded_write = d.bounded_write
terminal_stderr = d.terminal_stderr
ACCEPTED_RECEIPT = False

def publish_result(run,report,c,deadline,validate,reserve,ready):
 """Atomic rename alone accepts success. No fallible checks follow that boundary."""
 global ACCEPTED_RECEIPT
 pending=run/'RESULT.pending.json';final=run/'RESULT.json'
 try:
  need(not pending.exists() and not final.exists(),'receipt already exists')
  need(ready,'four-control terminal checks incomplete')
  success=dict(report,classification='four-instrumented-candidate-os-controls-pass',exit_code=0,
   terminal_cancellation_cutoff_sealed=True,owned_groups_confirmed_gone=True,
   receipt_acceptance_boundary='Only atomic rename of RESULT.pending.json to RESULT.json accepts this record. No fallible checks follow acceptance.',
   receipt_timing_scope='elapsed_seconds describes terminal preparation. Serialization/write/postwrite validation share the same60second sampled deadline.')
  # Cancellation remains active during serialization and pending-file I/O.
  raw=receipt_bytes(success);reserve(len(raw));bounded_write(pending,raw)
  validate();deadline.check();c.check()
  signal=c.seal()
  need(signal is None,'cancellation pending at publication seal')
  deadline.check()
  os.replace(pending,final)
  ACCEPTED_RECEIPT=True
  return True
 except BaseException as exc:
  if ACCEPTED_RECEIPT:return True
  report.update(classification='inconclusive',exit_code=2,receipt_publication_failure=type(exc).__name__+': '+str(exc))
  terminal_stderr(exc)
  try:pending.unlink(missing_ok=True)
  except BaseException as cleanup:
   report['pending_cleanup_failure']=type(cleanup).__name__+': '+str(cleanup);terminal_stderr(cleanup)
  try:
   raw=receipt_bytes(report);reserve(len(raw));bounded_write(final,raw)
  except BaseException as persistence:terminal_stderr(persistence)
  return False


def fresh_dependencies():
    assert (obs / 'dependencies.json').read_bytes() == dependency_bytes, 'dependency manifest drift'
    for path, entry in dependency_records.items():
        raw = Path(path).read_bytes()
        assert len(raw) == entry['bytes'] and hashlib.sha256(raw).hexdigest() == entry['sha256'], path
    assert hashlib.sha256(Path(__file__).read_bytes()).hexdigest() == record['parent_runner_sha256'], 'parent runner drift'


def final_known_inventory(summary):
    """Independent real inventory even after a failed control; never clears its failure."""
    groups = set(record['fixture_groups_observed'])
    groups.update(phase['process_group'] for phase in record['phases'] if phase.get('started'))
    try:
        for entry in events():
            if entry.get('event') == 'Popen.original' and entry.get('outcome') == 'returned':
                assert entry.get('test') in names and isinstance(entry.get('pid'), int)
                groups.add(entry['pid'])
        identities = summary.get('fixture_identities', {}) if summary else {}
        fixtures = set(record['fixture_groups_observed'])
        metadata_complete = (len(fixtures) == 4 and len(identities) == 4 and bool(record['phases']) and
            all(int(pid) == row['pid'] == row['pgid'] and row['uid'] == os.getuid() and row['starttime']
                for pid, row in identities.items()) and {int(pid) for pid in identities} == fixtures)
        deadline.check()
        # Do not call the failing resource monitor to manufacture an absence result.
        # Its earlier failure remains fatal; this is bounded terminal evidence only.
        raw = g.probe([str(g.PS), '-axo', 'pid=,pgid=,rss=,comm='])
        assert len(raw.encode()) <= 256 * 1024, 'terminal inventory byte cap'
        rows = g.parse_processes(raw)
        selected = [row for row in rows if row['pgid'] in groups]
        assert len(selected) <= 128, 'terminal known-group row cap'
        deadline.check()
        record['terminal_known_group_inventory'] = {'status': 'observed', 'pgids': sorted(groups),
            'identity_metadata_complete': bool(metadata_complete), 'rows': selected,
            'sampled_monotonic': time.monotonic()}
        absent = bool(metadata_complete and not selected)
        record['known_owned_groups_confirmed_absent'] = absent
        return absent
    except BaseException as exc:
        record['terminal_known_group_inventory'] = {'status': 'unavailable', 'pgids': sorted(groups),
            'identity_metadata_complete': False, 'error': (type(exc).__name__ + ': ' + str(exc))[:1024]}
        record['known_owned_groups_confirmed_absent'] = False
        terminal_stderr(exc)
        return False


def execute_review():
    summary = None
    artifacts = {}
    checks_ready = False
    with g.GLOBAL_LOCK.open('a') as lock, c:
        try:
            c.install()
            h.install_interrupt(c)
            fcntl.flock(lock.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
            child_exit = g.execute(command, obs, dict(os.environ), run, 'four-observed-os-controls', record, c)
            summary = json.loads((obs / 'summary.json').read_text())
            trace = events(terminal=True)
            assert summary['telemetry_complete'] and summary['final_inventory_complete'] and not summary['final_rows']
            assert summary['observer_complete'] and summary['descendant_identity_complete']
            assert child_exit == 0 and summary['original_exit'] == 0 and summary['original_classification'] == 'PASS'
            assert summary['testsRun'] == 4 and summary['failures'] == 0 and summary['errors'] == 0
            assert summary['test_outcomes'] == {name: 'PASS' for name in names}
            assert len(summary['fixture_identities']) == 4
            assert summary['outer_pgid'] == record['phases'][0]['process_group']
            rows = monitor(record, prelaunch=True)
            groups = set(record['fixture_groups_observed']) | {record['phases'][0]['process_group']}
            assert len(record['fixture_groups_observed']) == 4
            assert not any(row['pgid'] in groups for row in rows), 'known owned group remains'
            assert d.enc(d.fresh(b, g)) == d.enc(plan)
            fresh_dependencies()
            for path in [obs / name for name in ('summary.json', 'trace.jsonl', 'unittest.raw')] + list(run.glob('*.stdout')) + list(run.glob('*.stderr')):
                artifacts[str(path)] = hashlib.sha256(path.read_bytes()).hexdigest()
            record.update(tests_passed=4, trace_events=len(trace), artifact_sha256=artifacts,
                          resource_scope='sampled actual outer plus all observed fixture groups; no continuous hard-limit claim')
            deadline.check()
            c.check()
            checks_ready = True
        except BaseException as exc:
            c.defer()
            record['error'] = (type(exc).__name__ + ': ' + str(exc))[:2048]
            terminal_stderr(exc)
        finally:
            # Independent terminal inventory is attempted on both success and error paths.
            if summary is None:
                try: summary = json.loads((obs / 'summary.json').read_text())
                except BaseException as exc: record['terminal_summary_error'] = (type(exc).__name__ + ': ' + str(exc))[:1024]
            gone = final_known_inventory(summary)
            record.update(classification='inconclusive', exit_code=2, elapsed_seconds=time.monotonic()-started,
                terminal_cancellation_cutoff_sealed=False, cancellation_signal_count=c.received_count,
                cancellation_signals=list(c.received))
            def terminal_validate():
                deadline.check(); c.check(); d.pinned()
                assert d.enc(d.fresh(b, g)) == d.enc(plan), 'postwrite source closure drift'
                fresh_dependencies()
                for path, expected in artifacts.items():
                    assert hashlib.sha256(Path(path).read_bytes()).hexdigest() == expected, 'postwrite artifact drift'
                pending = run / 'RESULT.pending.json'
                pending_record = json.loads(pending.read_bytes())
                assert pending_record['classification'] == 'four-instrumented-candidate-os-controls-pass'
                assert pending_record['exit_code'] == 0 and pending_record['tests_passed'] == 4
                assert d.data_bytes(obs) + d.data_bytes(run) <= 1024 ** 2, 'postwrite diagnostic cap'
                assert d.data_bytes(obs) + d.data_bytes(run) <= 16 * 1024 ** 2, 'postwrite data cap'
                monitor(record, prelaunch=True)
                assert final_known_inventory(summary), 'postwrite owned inventory incomplete or group remains'
                deadline.check(); c.check()
                assert c.pending is None, 'cancellation pending during publication'
            def terminal_reserve(size):
                assert size <= 128 * 1024, 'terminal receipt cap'
                total = d.data_bytes(obs) + d.data_bytes(run)
                assert total + size <= 1024 ** 2, 'terminal diagnostic budget'
                assert total + size <= 16 * 1024 ** 2, 'terminal data budget'
                assert shutil.disk_usage(g.DATA).free >= 2 * 1024 ** 3 + size + 65536, 'terminal disk reserve'
            ready = checks_ready and gone and c.pending is None
            return 0 if publish_result(run, record, c, deadline, terminal_validate, terminal_reserve, ready) else 2


if __name__ == '__main__':
    try:
        code = execute_review()
        print(json.dumps({'run_directory': str(run),
            'classification': 'four-instrumented-candidate-os-controls-pass' if ACCEPTED_RECEIPT else record['classification'],
            'exit_code': code, 'error': record.get('error'), 'receipt': str(run / 'RESULT.json'),
            'elapsed_seconds': record['elapsed_seconds'], 'native_cases_run': 0}, indent=2))
        raise SystemExit(code)
    except BaseException as exc:
        if isinstance(exc, SystemExit): raise
        if ACCEPTED_RECEIPT: raise SystemExit(0)
        terminal_stderr(exc)
        raise SystemExit(2)
