"""Parent-owned, one-use supervision of four instrumented review controls."""
import ast
import fcntl
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import sys
import tempfile
import time

assert sys.flags.isolated and sys.flags.no_site and sys.dont_write_bytecode
prep = Path('/private/tmp/carry-proposal-native-review-20261030/preparation')
obs = Path('/private/tmp/carry-four-os-observer-preparation-20261030')
spec = importlib.util.spec_from_file_location('four_os_parent_guard', prep / 'driver.py')
d = importlib.util.module_from_spec(spec)
spec.loader.exec_module(d)
b, a, g, h, x, pins = d.modules()
plan = d.fresh(b, g)
assert d.enc(plan) == d.enc(d.read(prep / 'FRESH_PLAN.json'))
for path, entry in json.loads((obs / 'dependencies.json').read_text()).items():
    raw = Path(path).read_bytes()
    assert len(raw) == entry['bytes'] and hashlib.sha256(raw).hexdigest() == entry['sha256']
assert hashlib.sha256((obs / 'observe.py').read_bytes()).hexdigest() == 'ea17d153b40552b8e9939b1c436ed8d6976392dabfc6b96ee0acc6eadb6c1cc5'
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
        for path, entry in json.loads((obs / 'dependencies.json').read_text()).items():
            assert hashlib.sha256(Path(path).read_bytes()).hexdigest() == entry['sha256']
        deadline.check()
        c.check()
        record.update(classification='four-instrumented-candidate-os-controls-pass', tests_passed=4,
                      trace_events=len(trace), known_owned_groups_confirmed_absent=True)
        code = 0
    except BaseException as exc:
        c.defer()
        record['error'] = type(exc).__name__ + ': ' + str(exc)
    finally:
        record['elapsed_seconds'] = time.monotonic() - started
        record['exit_code'] = code
        with (run / 'PARENT_FOUR_OS_REVIEW.json').open('x') as handle:
            json.dump(record, handle, indent=2, sort_keys=True)
            handle.write('\n')
print(json.dumps({'run_directory': str(run), 'classification': record['classification'],
                  'exit_code': code, 'error': record.get('error'),
                  'elapsed_seconds': record['elapsed_seconds'], 'native_cases_run': 0}, indent=2))
raise SystemExit(code)
