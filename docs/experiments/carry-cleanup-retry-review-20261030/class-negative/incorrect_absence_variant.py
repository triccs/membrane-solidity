#!/usr/bin/env python3
"""Parent-run native diagnostic. Import has no filesystem/process side effects."""
from pathlib import Path
import argparse
import contextlib
import fcntl
import hashlib
import json
import os
import re
import shutil
import signal
import subprocess
import sys
import time
import uuid

ROOT = Path(__file__).resolve().parent
TEMPLATE = Path('/private/tmp/carry-full-close-candidate-integration')
MANIFEST_SHA = '28b3202cc47c6a46ad4ecbe65ba3c96b443ab2ef94d0b5992ec9b257e18d28e0'
FORGE = Path('/Users/EBmic/.foundry/bin/forge')
FORGE_SHA = 'f5457831a5740157932b8324cb8fd05390941ad23ef0db092acd074f1753bd07'
PS = Path('/bin/ps')
MEMORY = Path('/usr/bin/memory_pressure')
SYSCTL = Path('/usr/sbin/sysctl')
DATA = '/System/Volumes/Data'
GLOBAL_LOCK = Path('/private/tmp/carry-foundry-global.lock')
DISK_FLOOR = 1610612736
RSS_LIMIT = 2147483648
POLL_SECONDS = 0.2
SELECTOR = '^(CS3MockTransmuterIdentityTest|CdpTest|CarrySpineTest|CarrySpineWithdrawPokeTest|CS3ContainmentTest|CS3CoverageGasTest|CdpRouterTest|ContainmentChainRecallTest|CuratorCarryLedgerTest|CarryFullCloseMaturityEquivalenceTest|CarryStage5CompositionInvariantTest|R15ObservedExposureTest|R15TrackedAumTest|R22AllocatorCostBasisTest)$'
CONFIG_FILES = ('foundry.toml', 'remappings.txt', 'foundry.lock')


class ResourceAbort(RuntimeError):
    pass


class Cancelled(BaseException):
    def __init__(self, signum):
        self.signum = signum
        super().__init__(signal.Signals(signum).name)


class CancellationGuard:
    """Parent-only Python deferral; never changes an OS signal mask or child hook."""
    def __init__(self, report):
        self.report = report
        self.pending = None
        self.depth = 0
        self.previous = {}
        self.received = []
        self.received_count = 0
        self.sealed = False
        self.frozen_pending = None

    def __enter__(self):
        return self

    def __exit__(self, _kind, _value, _traceback):
        self.restore()

    def install(self):
        for signum in (signal.SIGTERM, signal.SIGHUP):
            self.previous[signum] = signal.getsignal(signum)
            signal.signal(signum, self.handle)

    def handle(self, signum, _frame):
        # Never raise asynchronously, including at entry to an exception handler.
        # Late signals cannot mutate the terminal report after the cutoff.
        if self.sealed:
            return
        self.received_count += 1
        if len(self.received) < 8:
            self.received.append(signal.Signals(signum).name)
        if self.pending is None:
            self.pending = signum

    def seal(self):
        # Caller first confirms owned groups are gone and validation is complete.
        # Set sealed FIRST: a handler between these assignments ignores the signal.
        self.sealed = True
        self.frozen_pending = self.pending
        return self.frozen_pending

    def defer(self):
        self.depth += 1

    def resume(self, check=True):
        self.depth -= 1
        if self.depth < 0:
            raise RuntimeError('unbalanced cancellation deferral')
        if check:
            self.check()

    def check(self):
        if not self.sealed and self.pending is not None and self.depth == 0:
            raise Cancelled(self.pending)

    def restore(self):
        for signum, previous in self.previous.items():
            signal.signal(signum, previous)


def digest(path):
    value = hashlib.sha256()
    with path.open('rb') as source:
        for chunk in iter(lambda: source.read(65536), b''):
            value.update(chunk)
    return value.hexdigest()


def scan_log_streams(streams, max_line_bytes=65536, max_total_bytes=67108864,
                     max_summary_lines=256, max_summary_bytes=65536):
    """Pure bounded-memory binary stream parser. A limit refuses completeness."""
    if min(max_line_bytes, max_total_bytes, max_summary_lines, max_summary_bytes) <= 0:
        raise ValueError('log parser limits must be positive')
    parsed = {'pass_lines': 0, 'fail_lines': 0, 'skip_lines': 0, 'summary': [],
              'compilation_file_counts': [], 'preprocessor_warning_observed': False,
              'log_parse_complete': True, 'log_parse_bound_exceeded': False,
              'log_parse_bytes': 0, 'log_parse_lines': 0}
    summary_bytes = 0

    def refuse(reason, bound=True):
        parsed['log_parse_complete'] = False
        parsed['log_parse_bound_exceeded'] = bound
        parsed['log_parse_error'] = reason
        parsed['counts_are_partial'] = True
        return parsed

    for stream in streams:
        while True:
            raw = stream.readline(max_line_bytes + 1)
            if not raw:
                break
            parsed['log_parse_bytes'] += len(raw)
            parsed['log_parse_lines'] += 1
            if len(raw) > max_line_bytes:
                return refuse('log line exceeds byte limit')
            if parsed['log_parse_bytes'] > max_total_bytes:
                return refuse('total parsed log bytes exceed limit')
            try:
                line = raw.decode('utf-8').rstrip('\r\n')
            except UnicodeDecodeError:
                return refuse('invalid UTF-8 in log; complete counters not asserted', False)
            for prefix, key in (('[PASS]', 'pass_lines'), ('[FAIL', 'fail_lines'), ('[SKIP', 'skip_lines')):
                if line.startswith(prefix):
                    parsed[key] += 1
            if line.startswith(('Ran ', 'Suite result:')):
                if len(parsed['summary']) >= max_summary_lines or summary_bytes + len(raw) > max_summary_bytes:
                    return refuse('summary retention limit exceeded')
                parsed['summary'].append(line)
                summary_bytes += len(raw)
            match = re.search(r'Compiling (\d+) files', line)
            if match:
                if len(parsed['compilation_file_counts']) >= 256:
                    return refuse('compilation message retention limit exceeded')
                parsed['compilation_file_counts'].append(int(match.group(1)))
            if 'failed preprocessing' in line.lower():
                parsed['preprocessor_warning_observed'] = True
    return parsed


def scan_log_paths(paths):
    with contextlib.ExitStack() as stack:
        streams = [stack.enter_context(path.open('rb')) for path in paths if path.exists()]
        return scan_log_streams(streams)


def write_json(path, value):
    with path.open('x') as output:
        json.dump(value, output, indent=2)
        output.write('\n')


def parse_memory(text):
    values = re.findall(r'System-wide memory free percentage:\s*(\d+)%', text, re.I)
    if len(values) != 1 or not 0 <= int(values[0]) <= 100:
        raise ResourceAbort('memory monitor unavailable or unrecognized output')
    return int(values[0])


def parse_processes(text):
    rows = []
    for line in text.splitlines():
        parts = line.strip().split(None, 3)
        if len(parts) != 4 or not all(re.fullmatch(r'\d+', x) for x in parts[:3]):
            raise ResourceAbort('process monitor unavailable or unrecognized row')
        rows.append({'pid': int(parts[0]), 'pgid': int(parts[1]),
                     'rss_bytes': int(parts[2]) * 1024, 'executable': parts[3]})
    if not any(row['pid'] == os.getpid() for row in rows):
        raise ResourceAbort('process inventory does not include this runner')
    return rows


def probe(command):
    try:
        return subprocess.run(command, check=True, capture_output=True, text=True, timeout=3).stdout
    except (OSError, subprocess.SubprocessError) as exc:
        raise ResourceAbort('resource probe failed: ' + type(exc).__name__) from exc


def heavy(row):
    name = Path(row['executable']).name
    return name in ('forge', 'anvil', 'solc') or name.startswith(('solc-', 'solc_v'))


def snapshot(report, prelaunch=False, pgid=None):
    rows = parse_processes(probe([str(PS), '-axo', 'pid=,pgid=,rss=,comm=']))
    free_percent = parse_memory(probe([str(MEMORY), '-Q']))
    try:
        free_bytes = shutil.disk_usage(DATA).free
    except OSError as exc:
        raise ResourceAbort('Data monitor unavailable') from exc
    rss = sum(row['rss_bytes'] for row in rows if row['pgid'] == pgid) if pgid else 0
    report['minimum_free_bytes'] = min(report.get('minimum_free_bytes', free_bytes), free_bytes)
    report['minimum_memory_free_percent'] = min(report.get('minimum_memory_free_percent', free_percent), free_percent)
    report['peak_process_group_rss_bytes'] = max(report.get('peak_process_group_rss_bytes', 0), rss)
    report['resource_samples'] = report.get('resource_samples', 0) + 1
    sample_time = time.monotonic()
    previous = report.get('last_resource_sample', {}).get('monotonic', sample_time)
    report['maximum_sample_gap_seconds'] = max(report.get('maximum_sample_gap_seconds', 0), sample_time - previous)
    report['last_resource_sample'] = {'monotonic': sample_time, 'free_bytes': free_bytes,
                                      'memory_free_percent': free_percent, 'group_rss_bytes': rss}
    if any(heavy(row) and (prelaunch or row['pgid'] != pgid) for row in rows):
        raise ResourceAbort('visible competing Forge/solc/Anvil process')
    if free_bytes < DISK_FLOOR:
        raise ResourceAbort('Data free bytes below 1.5 GiB')
    if free_percent < (25 if prelaunch else 15):
        raise ResourceAbort('memory free percentage below ' + ('25 prelaunch' if prelaunch else '15 live'))
    if rss > RSS_LIMIT:
        raise ResourceAbort('aggregate process-group RSS exceeds 2 GiB')
    return rows


def stop_group(proc):
    """Do not rely on the leader remaining alive while its compiler children exit."""
    try:
        os.killpg(proc.pid, signal.SIGTERM)
    except ProcessLookupError:
        return
    deadline = time.monotonic() + 5
    while time.monotonic() < deadline:
        proc.poll()
        try:
            os.killpg(proc.pid, 0)
        except ProcessLookupError:
            return
        except PermissionError:
            return
        time.sleep(0.1)
    try:
        os.killpg(proc.pid, signal.SIGKILL)
    except ProcessLookupError:
        pass
    proc.wait(timeout=5)


def execute(command, cwd, env, run, label, report, cancellation):
    cancellation.check()
    snapshot(report, prelaunch=True)
    cancellation.check()
    phase = {'label': label, 'command': command, 'cwd': str(cwd), 'started': False}
    report['phases'].append(phase)
    proc = None
    with (run / (label + '.stdout')).open('x') as output, (run / (label + '.stderr')).open('x') as error:
        try:
            cancellation.check()
            cancellation.defer()
            try:
                # SIGTERM/HUP may arrive while Popen returns but before assignment.
                # Defer only in this parent until the owned handle is assigned.
                proc = subprocess.Popen(command, cwd=cwd, env=env, stdout=output, stderr=error,
                                        start_new_session=True)
                phase['started'] = True
                phase['process_group'] = proc.pid
                if label == 'forge-test':
                    report['test_execution_started'] = True
            finally:
                cancellation.resume(check=False)
            cancellation.check()
            while proc.poll() is None:
                cancellation.check()
                sample_started = time.monotonic()
                snapshot(report, pgid=proc.pid)
                cancellation.check()
                time.sleep(max(0, POLL_SECONDS - (time.monotonic() - sample_started)))
            cancellation.check()
            phase['exit_code'] = proc.returncode
            rows = snapshot(report, pgid=proc.pid)
            if any(row['pgid'] == proc.pid for row in rows):
                raise ResourceAbort('child group remains after leader exit')
        except BaseException as exc:
            phase['interrupted_by'] = type(exc).__name__
            if proc is not None:
                phase['owned_group_cleanup_requested'] = True
                cancellation.defer()
                try:
                    stop_group(proc)
                finally:
                    # Keep deferral active while unwinding into main's receipt
                    # finalization. Repeated TERM/HUP cannot interrupt that handoff.
                    phase['exit_code'] = proc.poll()
            raise
    phase['stdout_sha256'] = digest(run / (label + '.stdout'))
    phase['stderr_sha256'] = digest(run / (label + '.stderr'))
    return phase['exit_code']


def inspect(root, files, exact_inventory=False):
    result = {}
    for rel, expected in files.items():
        if Path(rel).is_absolute() or '..' in Path(rel).parts:
            raise RuntimeError('unsafe manifest path')
        path = root / rel
        if any(part.is_symlink() for part in (path, *path.parents) if part != root.parent):
            raise RuntimeError('symlink input: ' + rel)
        result[rel] = digest(path)
        if result[rel] != expected:
            raise RuntimeError('input hash mismatch: ' + rel)
    if exact_inventory:
        actual = {str(p.relative_to(root)) for p in root.rglob('*')
                  if p.is_file() and p.relative_to(root).parts[0] not in ('out', 'cache')}
        if actual != set(files):
            raise RuntimeError('project input inventory changed')
    return result


def strip_comments(source):
    return re.sub(r'"(?:\\.|[^"\\])*"|\'(?:\\.|[^\'\\])*\'|/\*.*?\*/|//[^\n]*',
                  lambda m: m.group() if m.group()[0] in ('"', "'") else ' ' * len(m.group()),
                  source, flags=re.S)


def imports(source):
    result = []
    for statement in re.findall(r'\bimport\b([^;]*);', strip_comments(source)):
        quoted = re.findall(r'["\']([^"\']+)["\']', statement)
        if len(quoted) != 1 or '\\' in quoted[0]:
            raise RuntimeError('unsupported import syntax')
        result.append(quoted[0])
    return result


def resolve(root, importer, name, remappings, allow_dependency_symlinks=False):
    if name.startswith('.'):
        target = root / importer.parent / name
    else:
        mappings = []
        for value in remappings:
            prefix, target_prefix = value.split('=', 1)
            if ':' in prefix:
                raise RuntimeError('contextual remapping requires separate review')
            if name.startswith(prefix):
                mappings.append((len(prefix), target_prefix + name[len(prefix):]))
        target = root / max(mappings)[1] if mappings else root / name
    logical = Path(os.path.normpath(str(target)))
    if not logical.is_relative_to(root):
        raise RuntimeError('import logically escapes project: ' + name)
    relative = logical.relative_to(root)
    resolved = logical.resolve(strict=True)
    if not resolved.is_relative_to(root.resolve()) and not (allow_dependency_symlinks and relative.parts[0] == 'lib'):
        raise RuntimeError('import resolves outside pinned project: ' + name)
    return relative


def compare_imports(project, canonical, files, local_config, canonical_config):
    queue = sorted(rel for rel in files if rel.startswith(('contracts/', 'test/')) and rel.endswith('.sol'))
    seen = set()
    edges = []
    while queue:
        rel = queue.pop()
        if rel in seen:
            continue
        seen.add(rel)
        local = project / rel
        original = canonical / rel
        if rel == 'contracts/vaults/CuratorCarryLedger.sol':
            if digest(original) != 'fec1a31a6931c482f8c92aca32c366a65790624b949a8c1a4ce581c232b7cba8':
                raise RuntimeError('canonical Ledger baseline changed')
        elif digest(local) != digest(original):
            raise RuntimeError('canonical source differs: ' + rel)
        if imports(local.read_text()) != imports(original.read_text()):
            raise RuntimeError('canonical import statements changed: ' + rel)
        for name in imports(local.read_text()):
            a = resolve(project, Path(rel), name, local_config['remappings'])
            b = resolve(canonical, Path(rel), name, canonical_config['remappings'], allow_dependency_symlinks=True)
            if str(a) not in files or a != b:
                raise RuntimeError('canonical import-resolution difference: ' + rel + ' -> ' + name)
            local_sha, canonical_sha = digest(project / a), digest(canonical / b)
            variant_delta = str(a) == 'contracts/vaults/CuratorCarryLedger.sol'
            if variant_delta:
                if local_sha != '49d785b0ec4081db10e018ccf6824dd8907dc0881e2b65c9cc135adf57cc0c13' or canonical_sha != 'fec1a31a6931c482f8c92aca32c366a65790624b949a8c1a4ce581c232b7cba8':
                    raise RuntimeError('unexpected Ledger variant in import graph')
            elif local_sha != canonical_sha:
                raise RuntimeError('canonical imported bytes differ: ' + rel + ' -> ' + name)
            edges.append({'importer': rel, 'import': name, 'resolved': str(a), 'sha256': local_sha,
                          'canonical_sha256': canonical_sha, 'allowed_ledger_variant_delta': variant_delta})
            queue.append(str(a))
    return {'scope': 'Textual transitive import graph rooted at all frozen production/test Solidity files, not whole-project identity',
            'source_files': len(seen), 'edges': edges, 'edge_count': len(edges)}


def main():
    argparse.ArgumentParser(description=__doc__).parse_args()
    (ROOT / 'runs').mkdir(exist_ok=True)
    run = ROOT / 'runs' / ('candidate-native-integration-' + uuid.uuid4().hex)
    run.mkdir(exist_ok=False)
    report = {'receipt_directory': str(run), 'build_mode': 'native diagnostic; dynamic_test_linking=false',
              'expected_test_count': 284, 'test_execution_started': False, 'phases': [],
              'resource_abort': False, 'acceptance_claim': False, 'gas_comparison_claim': False,
              'limits': {'disk_free_bytes': DISK_FLOOR, 'prelaunch_memory_free_percent': 25,
                         'live_memory_free_percent': 15, 'process_group_rss_bytes': RSS_LIMIT,
                         'poll_seconds': POLL_SECONDS}, 'global_lock': str(GLOBAL_LOCK)}
    started = time.monotonic()
    code = 2
    project = run / 'project'
    files = None
    canonical = None
    cancellation = CancellationGuard(report)
    tools = {'forge': FORGE, 'ps': PS, 'memory_pressure': MEMORY, 'sysctl': SYSCTL,
             'runner': Path(__file__).resolve()}
    with GLOBAL_LOCK.open('a') as lock, cancellation:
        try:
            cancellation.install()
            cancellation.check()
            fcntl.flock(lock.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
            overrides = sorted(k for k in os.environ if k.startswith(('FOUNDRY_', 'DAPP_')))
            report['inherited_override_keys'] = overrides
            if overrides:
                raise RuntimeError('inherited FOUNDRY_/DAPP_ overrides refused')
            snapshot(report, prelaunch=True)
            report['host_ram_bytes'] = int(probe([str(SYSCTL), '-n', 'hw.memsize']).strip())
            if report['host_ram_bytes'] != 8589934592:
                raise RuntimeError('operational thresholds reviewed only for this 8-GiB host')
            report['executables_before_sha256'] = {name: digest(path) for name, path in tools.items()}
            if report['executables_before_sha256']['forge'] != FORGE_SHA:
                raise RuntimeError('pinned Forge executable changed')
            manifest = TEMPLATE / 'SOURCE_INPUTS.json'
            report['manifest_sha256'] = digest(manifest)
            if report['manifest_sha256'] != MANIFEST_SHA:
                raise RuntimeError('frozen source manifest changed')
            data = json.loads(manifest.read_text())
            files = data['source_config_sha256']
            if len(files) != 1445:
                raise RuntimeError('unexpected input count')
            canonical = Path(data['canonical_root'])
            report['template_before_sha256'] = inspect(TEMPLATE, files)
            report['canonical_config_before_sha256'] = {n: digest(canonical / n) for n in CONFIG_FILES}
            if any(report['canonical_config_before_sha256'][n] != files[n] for n in CONFIG_FILES):
                raise RuntimeError('canonical config bytes changed')
            project.mkdir()
            for rel in files:
                cancellation.check()
                snapshot_interval = len(report.get('copied_inputs', []))
                if snapshot_interval % 50 == 0:
                    snapshot(report, prelaunch=True)
                dest = project / rel
                dest.parent.mkdir(parents=True, exist_ok=True)
                with (TEMPLATE / rel).open('rb') as src, dest.open('xb') as target:
                    shutil.copyfileobj(src, target)
                report.setdefault('copied_inputs', []).append(rel)
            for name in ('out', 'cache'):
                (project / name).mkdir()
            report['before_sha256'] = inspect(project, files, True)
            report['config_before_sha256'] = {n: digest(project / n) for n in CONFIG_FILES}
            base_env = dict(os.environ)
            native_env = dict(base_env, FOUNDRY_DYNAMIC_TEST_LINKING='false')
            configs = {}
            for label, cwd, env in [('config-default', project, base_env),
                                    ('config-native', project, native_env),
                                    ('config-canonical', canonical, base_env)]:
                if execute([str(FORGE), 'config', '--json'], cwd, env, run, label, report, cancellation) != 0:
                    raise RuntimeError(label + ' query failed')
                cancellation.check()
                configs[label] = json.loads((run / (label + '.stdout')).read_text())
                cancellation.check()
            default, native, current = (configs[n] for n in ('config-default', 'config-native', 'config-canonical'))
            if set(default) != set(native) or {k for k in default if default[k] != native[k]} != {'dynamic_test_linking'}:
                raise RuntimeError('native/default effective-config difference is not solely dynamic linking')
            if default['dynamic_test_linking'] is not True or native['dynamic_test_linking'] is not False:
                raise RuntimeError('unexpected effective build mode')
            differences = {k: {'canonical': current.get(k), 'frozen': default.get(k)}
                           for k in set(current) | set(default) if current.get(k) != default.get(k)}
            if set(current) != set(default) or set(differences) - {'remappings'}:
                raise RuntimeError('canonical effective settings differ beyond remappings')
            report['effective_config_key_count'] = len(native)
            report['canonical_effective_differences'] = differences
            cancellation.check()
            graph = compare_imports(project, canonical, files, native, current)
            cancellation.check()
            write_json(run / 'import-resolution.json', graph)
            report['import_resolution_sha256'] = digest(run / 'import-resolution.json')
            report['import_source_files'] = graph['source_files']
            report['import_edges'] = graph['edge_count']
            report['preflight_complete'] = True
            command = [str(FORGE), 'test', '--offline', '-j', '1', '--fuzz-seed', '0x5c3',
                       '--fuzz-runs', '256', '--match-contract', SELECTOR, '-vv']
            report['command'] = command
            write_json(run / 'launch.json', report)
            code = execute(command, project, native_env, run, 'forge-test', report, cancellation)
            report['test_process_exit_code'] = code
        except Cancelled as exc:
            cancellation.defer()
            code = 128 + exc.signum
            report['cancelled'] = True
            report['cancellation_exit_signal'] = signal.Signals(exc.signum).name
        except ResourceAbort as exc:
            cancellation.defer()
            code = 86
            report['resource_abort'] = True
            report['resource_abort_reason'] = str(exc)
        except BaseException as exc:
            cancellation.defer()
            report['error'] = type(exc).__name__ + ': ' + str(exc)
        finally:
            # Repeated termination signals cannot interrupt cleanup/receipt writing.
            cancellation.defer()
            try:
                if files is not None:
                    report['template_after_sha256'] = inspect(TEMPLATE, files)
                    report['template_unchanged_after'] = report['template_after_sha256'] == report.get('template_before_sha256')
                if files is not None and project.exists():
                    report['after_sha256'] = inspect(project, files, True)
                    report['all_inputs_unchanged_after'] = report['after_sha256'] == report.get('before_sha256')
                    if not report['all_inputs_unchanged_after']:
                        raise RuntimeError('run input identity differs before/after')
                if canonical is not None:
                    report['canonical_config_after_sha256'] = {n: digest(canonical / n) for n in CONFIG_FILES}
                    if report['canonical_config_after_sha256'] != report['canonical_config_before_sha256']:
                        raise RuntimeError('canonical config changed during run')
                report['executables_after_sha256'] = {name: digest(path) for name, path in tools.items()}
                if 'executables_before_sha256' in report and report['executables_after_sha256'] != report['executables_before_sha256']:
                    raise RuntimeError('launched executable identity changed')
                if report.get('manifest_sha256') and digest(TEMPLATE / 'SOURCE_INPUTS.json') != report['manifest_sha256']:
                    raise RuntimeError('source manifest changed during run')
            except Exception as exc:
                report['identity_error'] = str(exc)
                if not report['resource_abort']:
                    code = 2
            for phase in report['phases']:
                for suffix in ('stdout', 'stderr'):
                    path = run / (phase['label'] + '.' + suffix)
                    if path.exists():
                        phase[suffix + '_sha256'] = digest(path)
            logs = [run / ('forge-test.' + suffix) for suffix in ('stdout', 'stderr')]
            try:
                report.update(scan_log_paths(logs))
            except Exception as exc:
                report.update(log_parse_complete=False, counts_are_partial=True,
                              log_parse_error=type(exc).__name__ + ': ' + str(exc))
                for key in ('pass_lines', 'fail_lines', 'skip_lines'):
                    report.setdefault(key, 0)
            report['observed_selection_matches_expected'] = (report['log_parse_complete'] and
                sum(report[k] for k in ('pass_lines', 'fail_lines', 'skip_lines')) == 284)
            if code == 0 and not report['log_parse_complete']:
                code = 2
                report['selection_error'] = 'bounded log parser cannot assert complete counters'
            if code == 0 and not report['observed_selection_matches_expected']:
                code = 2
                report['selection_error'] = 'zero-exit test count does not match the 284 expectation'
            remaining_groups = []
            for phase in report['phases']:
                if phase.get('started'):
                    try:
                        os.killpg(phase['process_group'], 0)
                    except ProcessLookupError:
                        continue
                    except OSError:
                        pass  # Unavailable group observation cannot prove completion.
                    remaining_groups.append(phase['process_group'])
            report['owned_groups_confirmed_gone'] = not remaining_groups
            if remaining_groups:
                code = 2
                report['cleanup_unresolved_groups'] = remaining_groups
                pending = cancellation.pending
            else:
                pending = cancellation.seal()
            report['terminal_cancellation_cutoff_sealed'] = cancellation.sealed
            report['cancellation_signal_count'] = cancellation.received_count
            report['cancellation_signals'] = list(cancellation.received)
            if pending is not None:
                code = 128 + pending
                report['cancelled'] = True
                report['cancellation_exit_signal'] = signal.Signals(pending).name
            report.update(exit_code=code, elapsed_seconds=time.monotonic() - started,
                          artifact_binding='NOT CHECKED; follow-up verifier required')
            write_json(run / 'result.json', report)
    print(json.dumps({'result': str(run / 'result.json'), 'exit_code': code}))
    return code


if __name__ == '__main__':
    sys.exit(main())
