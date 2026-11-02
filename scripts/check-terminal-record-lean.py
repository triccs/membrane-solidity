#!/usr/bin/env python3
"""Bounded CI evidence runner. Pure modes do NOT establish Lean acceptance.

Tool root of trust: official elan release install and the existing trusted CI cache.
Recorded binary/Std hashes identify the actual bytes; they are NOT independent
binary authentication. The 24 MiB cap covers captured subprocess streams only;
metadata is separate, and each actual-source snapshot has its own 8 MiB cap.
"""
import argparse
import difflib
import hashlib
import json
import os
from pathlib import Path
import re
import selectors
import shutil
import signal
import subprocess
import sys
import time

ROOT = Path(__file__).resolve().parents[1]
EXPORT = ROOT / 'docs/experiments/carry-terminal-record-proof-20261031'
PROJECT = ROOT / 'specs/lean'
MODEL = PROJECT / 'MembraneSpec/Keeper/ScheduledWorkBinding.lean'
CONTROLS = MODEL.with_name('TerminalRecordControls.lean')
PIN = 'leanprover/lean4:v4.13.0'
ORIGINAL = '7e23792824cd9ee3977fba1b489594e00cdafa6ce8cc4fd46ca4d3bae8008f42'
BASELINE = '090fa17e6cc2fc4a6140498e80c75b5c95eb263a33fc94f4346ae799b1f229eb'
PATCHED = '1a75850c4eba41c6c3d3639e239853b7b6bcb4c536b93ac03fa2b1cf997529e7'
MANIFEST_SHA256 = '6c6f1b29fa8a1cd9e554339ed07936cd629e7b4e16a72dd763fb85a8f51c5f34'
NS = 'MembraneSpec.Keeper.ScheduledWorkBinding'
ALLOWED_AXIOMS = {'propext', 'Classical.choice', 'Quot.sound'}
MAX_COMMAND_BYTES = 4 * 1024 * 1024
MAX_TOTAL_BYTES = 24 * 1024 * 1024  # Captured subprocess streams only, excluding metadata/snapshots.
MAX_SNAPSHOT_BYTES = 8 * 1024 * 1024


def require(condition, message):
    if not condition:
        raise ValueError(message)


def sha(data):
    return hashlib.sha256(data).hexdigest()


def positive(result):
    require(result['exit'] == 0 and result['reason'] == 'exited' and result.get('cleanup_complete', True),
            'positive command failed or process-group cleanup incomplete')
    require(not re.search(r'\berror:|\bsorry\b', result['stdout'] + result['stderr']),
            'positive contains error/sorry')


def semantic_negative(result):
    """Only the pinned false-decide diagnostic at the preserved line is success."""
    require(result['exit'] == 1 and result['reason'] == 'exited' and result.get('cleanup_complete') is True,
            'negative was not a normal Lean failure with complete cleanup')
    output = result['stdout'] + result['stderr']
    # Exact location comes from the independently pinned repaired manifest, never an unpinned input.
    line = semantic_negative_spec()['decide_line']
    # Lean 4.13's observed rendering qualifies BOTH private names and wraps after '='.
    # Accept only the two complete spellings of this same concrete proposition.
    qualified = re.escape(NS + '.TerminalRecordControls.')
    propositions = (r'startedStore\s+0\s+=\s+some\s+committedDemand',
                    qualified + r'startedStore\s+0\s+=\s+some\s+' + qualified + r'committedDemand')
    pattern = (re.escape(str(EXPORT)) + rf'/TerminalRecordExpectedFailure\.lean:{line}:2: error: tactic \'decide\' proved that the proposition\s+'
               + '(?:' + '|'.join(propositions) + ')' + r'\s+is false\s*')
    require(re.fullmatch(pattern, output.strip()) is not None,
            'negative was not the sole expected concrete false-decide diagnostic')


def axiom_reports(result, names):
    positive(result)
    text = result['stdout'] + result['stderr']
    reports = re.findall(r"'([^']+)' (?:depends on axioms: \[([^\]]*)\]|does not depend on any axioms)", text)
    require(len(reports) == len(names) and {name for name, _ in reports} == set(names),
            'missing/extra axiom reports')
    for name, axioms in reports:
        used = {item.strip() for item in axioms.split(',') if item.strip()}
        require(used <= ALLOWED_AXIOMS, f'unexpected axioms for {name}: {used}')


def published_manifest(data):
    # Independent published identity: a coordinated payload+manifest rewrite must fail.
    require(sha(data) == MANIFEST_SHA256, 'published manifest identity changed')
    return json.loads(data)


def semantic_negative_spec():
    spec = published_manifest((EXPORT / 'MANIFEST.json').read_bytes())['semantic_negative']
    require(spec['file'] == 'TerminalRecordExpectedFailure.lean' and
            type(spec['decide_line']) is int and spec['decide_line'] > 0 and
            spec['proposition'] == 'startedStore 0 = some committedDemand', 'negative manifest specification mismatch')
    return spec


def regenerated_patch(before, after):
    return ''.join(difflib.unified_diff(before.decode().splitlines(True), after.decode().splitlines(True),
                  'a/specs/lean/MembraneSpec/Keeper/ScheduledWorkBinding.lean',
                  'b/specs/lean/MembraneSpec/Keeper/ScheduledWorkBinding.lean')).replace(' \n', '\n')


def theorem_statements(source):
    """Static legacy statement preservation, modulo whitespace and bound next→successor spelling."""
    statements = {}
    for name, body in re.findall(r'^theorem (\w+)\b(.*?) :=', source.decode(), re.M | re.S):
        normalized = re.sub(r'\bnext\b', 'successor', body)
        statements[name] = re.sub(r'\s+', ' ', normalized).strip()
    return statements


def static_checks():
    manifest = published_manifest((EXPORT / 'MANIFEST.json').read_bytes())
    expected = {'LEGACY_COMPATIBILITY.patch', 'PROPOSED_TERMINAL_RECORD.patch', 'README.md',
                'ScheduledWorkBinding.original.lean', 'ScheduledWorkBinding.baseline.lean',
                'ScheduledWorkBinding.patched.lean', 'TerminalRecordControls.lean', 'TerminalRecordExpectedFailure.lean'}
    require(set(manifest['files']) == expected, 'unexpected manifest payload set')
    identities = {}
    for name, identity in manifest['files'].items():
        data = (EXPORT / name).read_bytes()
        require(len(data) == identity['bytes'] and sha(data) == identity['sha256'], f'payload mismatch: {name}')
        identities[name] = {'bytes': len(data), 'sha256': sha(data)}
    original = (EXPORT / 'ScheduledWorkBinding.original.lean').read_bytes()
    baseline = (EXPORT / 'ScheduledWorkBinding.baseline.lean').read_bytes()
    patched = (EXPORT / 'ScheduledWorkBinding.patched.lean').read_bytes()
    controls = (EXPORT / 'TerminalRecordControls.lean').read_bytes()
    negative = (EXPORT / 'TerminalRecordExpectedFailure.lean').read_bytes()
    require(sha(original) == ORIGINAL and sha(baseline) == BASELINE and sha(patched) == PATCHED,
            'original/corrected baseline/full-model identity mismatch')
    require(MODEL.read_bytes() == patched, 'canonical patched identity mismatch')
    require(controls.startswith(patched) and negative.startswith(controls), 'embedded prefix mismatch')
    suffix = controls[len(patched):]
    require(CONTROLS.read_bytes() == b'import MembraneSpec.Keeper.ScheduledWorkBinding\n' + suffix,
            'imported companion suffix mismatch')
    location = semantic_negative_spec()
    require(negative.splitlines()[location['decide_line'] - 1] == b'  decide', 'negative line moved')
    require(negative[len(controls):] == b'\nnamespace MembraneSpec.Keeper.ScheduledWorkBinding.TerminalRecordControls\n-- EXPECTED SEMANTIC FAILURE: same concrete legal start used by semantic_negative_witness.\nexample : startedStore 0 = some committedDemand := by\n  decide\nend MembraneSpec.Keeper.ScheduledWorkBinding.TerminalRecordControls\n', 'negative payload changed')
    compatibility = (EXPORT / 'LEGACY_COMPATIBILITY.patch').read_text()
    property_patch = (EXPORT / 'PROPOSED_TERMINAL_RECORD.patch').read_text()
    require(regenerated_patch(original, baseline) == compatibility, 'compatibility patch differs')
    require(regenerated_patch(baseline, patched) == property_patch, 'preservation patch differs')
    additions = [line for line in property_patch.splitlines() if line.startswith('+') and not line.startswith('+++')]
    deletions = [line for line in property_patch.splitlines() if line.startswith('-') and not line.startswith('---')]
    require(len(additions) == 25 and not deletions, 'property patch must contain only the preserved 25 additions')
    legacy, corrected, full = map(theorem_statements, (original, baseline, patched))
    require(len(legacy) == 12 and legacy == corrected, 'legacy theorem statement lost/changed')
    require(len(full) == 14 and {name: full[name] for name in legacy if name in full} == legacy and
            set(full) - set(legacy) == {'store_step_preserves_terminal_record', 'run_preserves_terminal_record'},
            'full model must preserve legacy statements and add only two terminal-record lemmas')
    require(manifest['source']['original_sha256'] == ORIGINAL and
            manifest['source']['corrected_baseline_sha256'] == BASELINE and
            manifest['source']['full_patched_sha256'] == PATCHED and
            manifest['source']['original_commit'] == 'ea0e97ebc9039e055b596ad2c1e01bf624e30af4',
            'manifest source lineage mismatch')
    require((PROJECT / 'lean-toolchain').read_text().strip() == PIN, 'toolchain pin changed')
    require('globs := #[.andSubmodules `MembraneSpec]' in (PROJECT / 'lakefile.lean').read_text(),
            'project no longer includes controls')
    for source in [baseline, patched, suffix]:
        code = re.sub(r'/\-.*?\-/', '', source.decode(), flags=re.S)
        code = re.sub(r'--[^\n]*', '', code)
        require(not re.search(r'\b(sorry|axiom|unsafe|native_decide|implemented_by|extern)\b', code),
                'proof bypass in checked input')
    return identities


def ci_environment():
    """No compiler/install subprocess, or project cleanup, is authorized on the host."""
    require(os.environ.get('CI') == 'true' and os.environ.get('GITHUB_ACTIONS') == 'true',
            'compiler/install runner is restricted to GitHub Actions CI')
    require(os.environ.get('RUNNER_ENVIRONMENT') == 'github-hosted', 'requires GitHub-hosted runner')
    require(Path(os.environ.get('GITHUB_WORKSPACE', '/nonexistent')).resolve() == ROOT,
            'checkout is not the GitHub-owned workspace')


def exact_version(text, tool):
    prefix = r'^Lean \(' if tool == 'lean' else r'^Lake version [^\n]*\(Lean version '
    if tool == 'lean':
        prefix += 'version '
    require(re.search(prefix + r'4\.13\.0(?=[, )])', text) is not None,
            f'{tool} exact version mismatch')


def write_json(path, data):
    path.write_text(json.dumps(data, indent=2, sort_keys=True) + '\n')


def source_snapshot(evidence, label):
    """Copy actual source bytes and stable name/hash inventory; exclude dependency/build caches."""
    inputs = {ROOT / '.github/workflows/lean.yml', Path(__file__)}
    for root in (EXPORT, PROJECT):
        for directory, dirs, files in os.walk(root, followlinks=False):
            for name in dirs:
                require(not (Path(directory) / name).is_symlink(), 'source directory symlink forbidden')
            dirs[:] = [name for name in dirs if name not in ('.lake', '__pycache__')]
            inputs.update(Path(directory) / name for name in files)
    inventory, size = {}, 0
    target = evidence / ('sources-' + label)
    for path in sorted(inputs):
        relative = path.relative_to(ROOT)
        if '.lake' in relative.parts or '__pycache__' in relative.parts:
            continue
        require(not path.is_symlink(), f'source symlink forbidden: {relative}')
        if not path.is_file():
            continue
        data = path.read_bytes()
        size += len(data)
        require(size <= MAX_SNAPSHOT_BYTES, 'source snapshot byte budget exceeded')
        copy = target / relative
        copy.parent.mkdir(parents=True, exist_ok=True)
        copy.write_bytes(data)
        inventory[str(relative)] = {'sha256': sha(data), 'bytes': len(data)}
    write_json(evidence / ('sources-' + label + '.json'), inventory)
    return inventory


def unchanged_sources(before, after):
    # Lake creates its dependency lockfile if absent in this source checkout.
    lock = 'specs/lean/lake-manifest.json'
    allowed_generated = {lock} if lock not in before else set()
    require(before == {k: v for k, v in after.items() if k not in allowed_generated},
            'source/config name or byte identity changed during verification')


def tool_identity(binaries):
    identities = {}
    for name, path in binaries.items():
        data = path.read_bytes()
        require(path.name == name and data.startswith(b'\x7fELF'), 'not a resolved real ELF tool binary')
        identities[name] = {'path': str(path), 'sha256': sha(data)}
    lean = binaries['lean']
    std = lean.parent.parent / 'lib/lean'
    files = [std / 'Std.olean', *sorted((std / 'Std').rglob('*.olean'))]
    require(len(files) > 1 and all(p.is_file() for p in files), 'bundled Std missing')
    identities['bundled_std'] = {str(p.relative_to(std)): sha(p.read_bytes()) for p in files}
    return identities


def clean_project_build(evidence):
    ci_environment()
    build = PROJECT / '.lake/build'
    require(ROOT == Path(os.environ['GITHUB_WORKSPACE']).resolve(), 'cleanup outside workspace')
    for path in (PROJECT, PROJECT / '.lake', build):
        require(not path.is_symlink(), f'cleanup symlink forbidden: {path}')
    require(build.resolve() == ROOT / 'specs/lean/.lake/build', 'cleanup escaped exact project build')
    record = {'path': str(build), 'existed': build.exists(), 'scope': 'root project build ONLY; dependency cache retained'}
    write_json(evidence / 'project-clean-build.json', record | {'status': 'started'})
    if build.exists():
        require(build.is_dir(), 'project build is not a directory')
        shutil.rmtree(build)
    require(not build.exists(), 'root project build cleanup incomplete')
    write_json(evidence / 'project-clean-build.json', record | {'status': 'removed/absent'})


def unreaped_child_status(proc):
    """Linux CI: observe only; WNOWAIT reserves the child PID until owned cleanup."""
    require(proc.returncode is None, 'leader was already reaped; group ownership unavailable')
    return os.waitid(os.P_PID, proc.pid, os.WEXITED | os.WNOHANG | os.WNOWAIT)


def cleanup_owned_group(proc, record):
    """Signal only while the verified child leader remains unreaped; reap once afterwards."""
    code, cleanup = None, False
    try:
        unreaped_child_status(proc)  # Raises ChildProcessError if it is no longer our child.
        require(os.getpgid(proc.pid) == proc.pid, 'leader no longer owns the expected group')
        record['group_ownership'] = 'verified own unreaped child leader and matching PGID'
        try:
            os.killpg(proc.pid, signal.SIGKILL)
            record['process_group_signal'] = 'SIGKILL before reap'
        except ProcessLookupError:
            record['process_group_signal'] = 'already absent before reap'
        code = proc.wait(timeout=5)  # The sole reap, AFTER all mutating group signals.
        record['leader_reaped'] = True
        # No mutating group signal is permitted after wait(), including on probe failure.
        deadline = time.monotonic() + 2
        while True:
            try:
                os.killpg(proc.pid, 0)  # Read-only absence probe; never kills a reused PGID.
            except ProcessLookupError:
                cleanup = True
                break
            if time.monotonic() >= deadline:
                break
            time.sleep(0.05)
    except BaseException as exc:
        record['cleanup_exception'] = repr(exc)
    return code, cleanup


class Runner:
    def __init__(self, evidence):
        self.evidence = evidence
        evidence.mkdir(parents=True, exist_ok=False)
        self.total = 0
        self.records = []

    def run(self, label, argv, cwd=ROOT, timeout=120):
        """Retain bounded streams and metadata; finally clean the owned process group on every exit."""
        ci_environment()
        record = {'label': label, 'argv': list(map(str, argv)), 'cwd': str(cwd), 'timeout_seconds': timeout}
        env = os.environ.copy()
        env['ELAN_TOOLCHAIN'] = PIN
        for name in ('LEAN_PATH', 'LEAN_SRC_PATH', 'LEAN_SYSROOT', 'LAKE_HOME'):
            env.pop(name, None)
        started = time.monotonic()
        streams = {'stdout': bytearray(), 'stderr': bytearray()}
        proc, selector = None, selectors.DefaultSelector()
        reason, size, code, cleanup = 'exception', 0, None, False
        try:
            proc = subprocess.Popen(record['argv'], cwd=cwd, env=env, stdout=subprocess.PIPE,
                                    stderr=subprocess.PIPE, start_new_session=True)
            record['owned_process_group'] = proc.pid
            for name in streams:
                selector.register(getattr(proc, name), selectors.EVENT_READ, name)
            reason = 'exited'
            while selector.get_map():
                if time.monotonic() - started > timeout:
                    reason = 'timeout'
                    break
                for key, _ in selector.select(timeout=0.1):
                    remaining = min(MAX_COMMAND_BYTES - size, MAX_TOTAL_BYTES - self.total - size)
                    # The one-byte probe detects overflow without retaining beyond the exact cap.
                    data = os.read(key.fileobj.fileno(), min(65536, max(1, remaining + 1)))
                    if not data:
                        selector.unregister(key.fileobj)
                        continue
                    kept = data[:max(0, remaining)]
                    streams[key.data].extend(kept)
                    size += len(kept)
                    if len(data) > len(kept):
                        reason = 'evidence-limit'
                        break
                if reason != 'exited':
                    break
            if reason == 'exited':
                # EOF can precede exit. Observe without poll()/wait(), retaining leader identity.
                while unreaped_child_status(proc) is None:
                    if time.monotonic() - started > timeout:
                        reason = 'timeout'
                        break
                    time.sleep(0.05)
        except BaseException as exc:
            record['exception'] = repr(exc)
            raise
        finally:
            selector.close()
            if proc is not None:
                try:
                    code, cleanup = cleanup_owned_group(proc, record)
                finally:
                    proc.stdout.close()
                    proc.stderr.close()
            else:
                cleanup = True  # Popen failed before a process group existed.
            for name, data in streams.items():
                (self.evidence / f'{label}.{name}').write_bytes(data)
                record[name] = data.decode(errors='replace')
            self.total += size
            record.update(exit=code, reason=reason, cleanup_complete=cleanup,
                          captured_stream_bytes=size, seconds=round(time.monotonic() - started, 3))
            self.records.append(record)
            write_json(self.evidence / f'{label}.json', {k: v for k, v in record.items() if k not in streams})
            print(f'{label}: exit={code} reason={reason} cleanup={cleanup}', flush=True)
        require(cleanup, 'owned command process group remains; acceptance forbidden')
        return record


def theorem_names(source, namespace):
    return [namespace + '.' + name for name in re.findall(r'^theorem (\w+)', source, re.M)]


def dependency_identity(runner):
    """Retain resolved Lake lockfile and dependency git identities after the build, also on failure."""
    record = {}
    lock = PROJECT / 'lake-manifest.json'
    if lock.is_file():
        data = lock.read_bytes()
        require(len(data) <= MAX_SNAPSHOT_BYTES, 'dependency manifest evidence too large')
        (runner.evidence / 'resolved-lake-manifest.json').write_bytes(data)
        record['manifest_sha256'] = sha(data)
        packages = json.loads(data).get('packages', [])
        for package in packages:
            name = package['name']
            require(re.fullmatch(r'[A-Za-z0-9_-]+', name) is not None, 'unsafe dependency name')
            path = PROJECT / '.lake/packages' / name
            require(not path.is_symlink() and path.resolve().parent == (PROJECT / '.lake/packages').resolve(),
                    'dependency path escaped package directory')
            if path.is_dir():
                for kind, args in [('head', ['rev-parse', 'HEAD']), ('status', ['status', '--porcelain'])]:
                    result = runner.run('dependency-' + name + '-' + kind, ['git', '-C', path, *args])
                    positive(result)
                    record.setdefault(name, {})[kind] = result['stdout'].strip()
    write_json(runner.evidence / 'resolved-dependencies.json', record)
    return record


def execute(evidence):
    ci_environment()  # BEFORE any installer/compiler or other subprocess.
    runner = Runner(evidence)
    summary = {'status': 'FAIL; no acceptance', 'scope': 'abstract Lean model only',
               'invocation': sys.argv, 'command_captured_stream_budget_bytes': MAX_COMMAND_BYTES,
               'total_captured_stream_budget_bytes': MAX_TOTAL_BYTES,
               'budget_scope': 'stdout/stderr only; metadata excluded; source snapshots each bounded separately',
               'source_snapshot_budget_bytes_each': MAX_SNAPSHOT_BYTES,
               'tool_root_of_trust': 'official elan release installation / existing trusted GitHub Actions toolchain cache; hashes identify bytes, not independent binary authentication'}
    before, binaries, tools_before, build_attempted = None, {}, None, False
    try:
        before = source_snapshot(evidence, 'start')
        positive(runner.run('classifier-self-tests', [sys.executable, Path(__file__), '--self-test']))
        summary['payloads'] = static_checks()
        for label, args in [('source-head', ['git', 'rev-parse', 'HEAD']),
                            ('source-branch', ['git', 'branch', '--show-current']),
                            ('source-status', ['git', 'status', '--porcelain']),
                            ('source-diff', ['git', 'diff', '--binary', 'HEAD', '--',
                             'specs/lean', '.github/workflows/lean.yml', 'scripts/check-terminal-record-lean.py'])]:
            positive(runner.run(label, args))
        positive(runner.run('install-pinned', ['elan', 'toolchain', 'install', PIN], timeout=240))
        for tool in ('lean', 'lake'):
            result = runner.run(f'resolve-{tool}', ['elan', 'which', tool])
            positive(result)
            binary = Path(result['stdout'].strip()).resolve(strict=True)
            require(binary.name == tool and binary.is_file() and binary.read_bytes().startswith(b'\x7fELF'), 'invalid resolved tool')
            binaries[tool] = binary
            version = runner.run(f'version-{tool}', [binary, '--version'])
            positive(version)
            exact_version(version['stdout'], tool)
        lean, lake = binaries['lean'], binaries['lake']
        require(lean.parent == lake.parent, 'tools are from different installations')
        prefix = runner.run('lean-prefix', [lean, '--print-prefix'])
        positive(prefix)
        require(Path(prefix['stdout'].strip()).resolve() == lean.parent.parent, 'unexpected compiler prefix')
        tools_before = tool_identity(binaries)
        write_json(evidence / 'tool-identities-start.json', tools_before)
        for name in ('ScheduledWorkBinding.baseline.lean', 'ScheduledWorkBinding.patched.lean', 'TerminalRecordControls.lean'):
            positive(runner.run('standalone-' + name[:-5], [lean, EXPORT / name], cwd=EXPORT))
        model = MODEL.read_text()
        suffix = (EXPORT / 'TerminalRecordControls.lean').read_text()[len(model):]
        names = theorem_names(model, NS) + theorem_names(suffix, NS + '.TerminalRecordControls')
        report = evidence / 'StandaloneTerminalRecordAxioms.lean'
        report.write_text((EXPORT / 'TerminalRecordControls.lean').read_text() + '\n' +
                          '\n'.join('#print axioms ' + name for name in names) + '\n')
        axiom_reports(runner.run('standalone-axioms', [lean, report], cwd=EXPORT), names)
        # Exact exported file retains private constants and the pinned repaired negative location.
        semantic_negative(runner.run('semantic-negative', [lean, EXPORT / 'TerminalRecordExpectedFailure.lean'], cwd=EXPORT))
        clean_project_build(evidence)
        build_attempted = True
        positive(runner.run('full-lake-build', [lake, 'build'], cwd=PROJECT, timeout=900))
        outputs = {}
        for module in ('ScheduledWorkBinding', 'TerminalRecordControls'):
            output = PROJECT / '.lake/build/lib/MembraneSpec/Keeper' / (module + '.olean')
            require(output.is_file() and not output.is_symlink(), f'fresh project output missing: {module}')
            data = output.read_bytes()
            outputs[str(output.relative_to(PROJECT))] = {'sha256': sha(data), 'bytes': len(data),
                                                       'mtime_ns': output.stat().st_mtime_ns}
        write_json(evidence / 'fresh-project-olean-outputs.json', outputs)
        report = evidence / 'ProjectTerminalRecordAxioms.lean'
        report.write_text('import MembraneSpec.Keeper.TerminalRecordControls\n' +
                          '\n'.join('#print axioms ' + name for name in names) + '\n')
        axiom_reports(runner.run('project-axioms', [lake, 'env', 'lean', report], cwd=PROJECT), names)
        summary['status'] = 'PASS: pinned corrected legacy baseline, full-model positives, semantic negative, and full current project'
    except BaseException as exc:
        summary['failure'] = repr(exc)
        raise
    finally:
        try:
            if build_attempted:
                summary['resolved_dependencies'] = dependency_identity(runner)
                require('mathlib' in summary['resolved_dependencies'], 'resolved Mathlib git identity missing')
            after = source_snapshot(evidence, 'end')
            if before is not None:
                unchanged_sources(before, after)
            if tools_before is not None:
                tools_after = tool_identity(binaries)
                write_json(evidence / 'tool-identities-end.json', tools_after)
                require(tools_before == tools_after, 'Lean/Lake binary or bundled Std changed')
            static_checks()
        except BaseException as exc:
            summary['status'] = 'FAIL; no acceptance'
            summary['final_identity_failure'] = repr(exc)
            raise
        finally:
            write_json(evidence / 'summary.json', summary)


def lifecycle_self_test():
    """Pure mocked ordering regression, NOT real PID-reuse reproduction or compiler evidence."""
    from contextlib import ExitStack
    from types import SimpleNamespace
    from unittest.mock import patch

    for mode in ('normal', 'timeout', 'cancelled', 'ownership-lost'):
        events, records = [], []

        class Sink:
            def __truediv__(self, _name):
                return self

            def write_bytes(self, _data):
                pass

        class Stream:
            def close(self):
                pass

        class Process:
            pid, returncode = 12345, None
            stdout, stderr = Stream(), Stream()

            def wait(self, timeout):
                require(self.returncode is None, 'synthetic leader reaped twice')
                events.append('reap')
                self.returncode = 0 if mode == 'normal' else -9
                return self.returncode

        proc = Process()

        class Selector:
            def register(self, *_args):
                pass

            def get_map(self):
                if mode == 'cancelled':
                    raise KeyboardInterrupt('synthetic cancellation')
                return {}

            def close(self):
                pass

        def waitid(*_args):
            require(proc.returncode is None, 'observed exit after leader reap')
            events.append('observe-owned-child')
            if mode == 'ownership-lost':
                raise ChildProcessError('synthetic ownership lost')
            return None if mode == 'timeout' else SimpleNamespace(si_pid=proc.pid)

        def getpgid(_pid):
            events.append('verify-pgid')
            return proc.pid

        def killpg(_pid, sig):
            if sig == 0:
                events.append('readonly-probe')
                raise ProcessLookupError()
            require(sig == signal.SIGKILL and proc.returncode is None,
                    'mutating group signal after reap')
            events.append('group-kill')

        ticks = iter(range(100))
        runner = Runner.__new__(Runner)
        runner.evidence, runner.total, runner.records = Sink(), 0, records
        with ExitStack() as mocks:
            for target, value in [('ci_environment', lambda: None),
                                  ('subprocess.Popen', lambda *_a, **_k: proc),
                                  ('selectors.DefaultSelector', Selector),
                                  ('os.waitid', waitid), ('os.getpgid', getpgid), ('os.killpg', killpg),
                                  ('time.monotonic', lambda: next(ticks)), ('time.sleep', lambda _s: None),
                                  ('write_json', lambda *_a: None), ('print', lambda *_a, **_k: None)]:
                mocks.enter_context(patch(__name__ + '.' + target, value, create=True))
            try:
                result = runner.run('synthetic-lifecycle', ['NO-REAL-PROCESS'], timeout=0 if mode == 'timeout' else 120)
            except KeyboardInterrupt:
                require(mode == 'cancelled', 'unexpected synthetic cancellation')
            except (ChildProcessError, ValueError):
                require(mode == 'ownership-lost', 'unexpected synthetic ownership failure')
            else:
                require(mode in ('normal', 'timeout') and result['cleanup_complete'], 'wrong lifecycle result')
                require(result['reason'] == ('timeout' if mode == 'timeout' else 'exited'), 'wrong exit reason')
        if mode == 'ownership-lost':
            require('group-kill' not in events and 'reap' not in events,
                    'ownership-lost path signalled/reaped an unowned leader')
            require(records and not records[0]['cleanup_complete'], 'ownership loss accepted')
        else:
            require(events.count('reap') == 1 and events.count('group-kill') == 1,
                    'expected exactly one owned kill and reap')
            require(events.index('group-kill') < events.index('reap') < events.index('readonly-probe'),
                    'owned group signalling did not precede leader reap')
            require(events.index('observe-owned-child') < events.index('verify-pgid') < events.index('group-kill'),
                    'child ownership not established before signalling')
            require(records and records[0]['cleanup_complete'], 'synthetic cleanup not recorded')


def self_test():
    """Pure synthetic classifier/provenance/lifecycle tests; no Lean execution or acceptance."""
    lifecycle_self_test()
    line = semantic_negative_spec()['decide_line']
    good = {'exit': 1, 'reason': 'exited', 'cleanup_complete': True,
            'stdout': str(EXPORT) + f"/TerminalRecordExpectedFailure.lean:{line}:2: error: tactic 'decide' proved that the proposition\n  startedStore 0 = some committedDemand\nis false\n", 'stderr': ''}
    # Actual third-CI Lean 4.13 proposition rendering; only the checkout path is parameterized.
    qualified = good | {'stdout': good['stdout'].replace(
        '  startedStore 0 = some committedDemand',
        '  MembraneSpec.Keeper.ScheduledWorkBinding.TerminalRecordControls.startedStore 0 =\n'
        '    some MembraneSpec.Keeper.ScheduledWorkBinding.TerminalRecordControls.committedDemand')}
    for accepted in (good, qualified):
        semantic_negative(accepted)
        for change in ({'exit': 0}, {'exit': 124}, {'reason': 'timeout'}, {'reason': 'evidence-limit'},
                       {'cleanup_complete': False}, {'cleanup_complete': None},
                       {'stdout': accepted['stdout'].replace(f'{line}:2', f'{line + 1}:2')},
                       {'stdout': accepted['stdout'] + 'error: unknown identifier\n'},
                       {'stdout': "error: unknown module prefix 'Std'\n"},
                       {'stdout': "error: unexpected token; expected term\n"},
                       {'stdout': accepted['stdout'].replace('startedStore', 'otherStore')},
                       {'stdout': accepted['stdout'].replace('committedDemand', 'otherDemand')}):
            try:
                semantic_negative(accepted | change)
            except ValueError:
                pass
            else:
                raise AssertionError(f'accepted invalid negative: {change}')
    for namespace in ('Other.TerminalRecordControls', NS + '.OtherControls'):
        try:
            semantic_negative(qualified | {'stdout': qualified['stdout'].replace(
                NS + '.TerminalRecordControls', namespace)})
        except ValueError:
            pass
        else:
            raise AssertionError('accepted wrong qualified namespace')
    try:
        semantic_negative({key: value for key, value in qualified.items() if key != 'cleanup_complete'})
    except ValueError:
        pass
    else:
        raise AssertionError('accepted absent cleanup evidence')
    clean = {'exit': 0, 'reason': 'exited', 'stdout': "'N.t' depends on axioms: [propext, Classical.choice, Quot.sound]\n", 'stderr': ''}
    axiom_reports(clean, ['N.t'])
    for change in ({'stdout': clean['stdout'].replace('propext', 'sorryAx')},
                   {'stdout': clean['stdout'].replace('propext', 'N.userAxiom')},
                   {'stdout': ''}, {'stderr': 'warning: declaration uses sorry'}, {'exit': 1}):
        try:
            axiom_reports(clean | change, ['N.t'])
        except ValueError:
            pass
        else:
            raise AssertionError(f'accepted invalid axioms: {change}')
    exact_version('Lean (version 4.13.0, x86_64, Release)', 'lean')
    exact_version('Lake version 5.0.0 (Lean version 4.13.0)', 'lake')
    for tool, version in [('lean', 'Lean (version 4.13.01, x86_64)'),
                          ('lake', 'Lake version 5.0.0 (Lean version 4.13.0-rc1)')]:
        try:
            exact_version(version, tool)
        except ValueError:
            pass
        else:
            raise AssertionError('accepted nonexact tool version')
    # Reproduce the parent counterexample without changing any real payload file.
    # Mutate a positive theorem name consistently in both exports and update their manifest hashes.
    manifest_bytes = (EXPORT / 'MANIFEST.json').read_bytes()
    manifest = published_manifest(manifest_bytes)
    for name in ('TerminalRecordControls.lean', 'TerminalRecordExpectedFailure.lean'):
        data = (EXPORT / name).read_bytes()
        changed = data.replace(b'theorem legal_admission :', b'theorem renamed_admission :')
        require(changed != data, 'counterexample mutation did not change theorem')
        manifest['files'][name] = {'bytes': len(changed), 'sha256': sha(changed)}
    coordinated = json.dumps(manifest, indent=2).encode() + b'\n'
    try:
        published_manifest(coordinated)
    except ValueError as exc:
        require('published manifest identity changed' in str(exc), 'wrong rejection reason')
    else:
        raise AssertionError('accepted coordinated manifest+payload rewrite')
    require(sha(b'abc') == 'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad', 'hash self-test')
    print('PASS: pure classifier/provenance/mocked-lifecycle self-tests ONLY; Lean acceptance NOT RUN')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--self-test', action='store_true')
    parser.add_argument('--static-only', action='store_true')
    parser.add_argument('--evidence-dir', type=Path)
    args = parser.parse_args()
    if args.self_test:
        self_test()
    elif args.static_only:
        print(json.dumps(static_checks(), indent=2))
        print('PASS: static input identities ONLY; Lean acceptance NOT RUN')
    else:
        if args.evidence_dir is None:
            parser.error('--evidence-dir required')
        def cancelled(signum, _frame):
            raise KeyboardInterrupt(f'CI cancellation signal {signum}')
        previous_sigterm = signal.signal(signal.SIGTERM, cancelled)
        try:
            execute(args.evidence_dir.resolve())
        finally:
            signal.signal(signal.SIGTERM, previous_sigterm)
