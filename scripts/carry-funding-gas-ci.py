#!/usr/bin/env python3
"""Hosted-CI guardian for the carry component driver.

No native work is available outside --run on an exact GitHub-hosted workspace.
Candidate evidence is retained on failure. Only independent live verification
AND successful owned-process cleanup can create accepted.json. No gas limits,
production-capacity conclusions, custody claims or economic recommendations.
"""
import argparse
import hashlib
import http.client
import json
import os
from pathlib import Path
import re
import signal
import subprocess
import sys
import threading
import time
import urllib.parse

MATRIX = ((32, 0, 2), (128, 0, 2), (512, 0, 2),
          (128, 112, 2), (128, 0, 32), (128, 112, 32))
NAMES = ('BridgeRecoveryLedger', 'BridgeRecoveryFactory', 'BridgeRecoveryAuthority',
         'BridgeRecoveryVault', 'BridgeFundingReconciler', 'BridgeFundingGasFixture')
PINS = {'scripts/carry-funding-gas.py': '9a80cc251a88ccff6d5568a476b31991c8f43f9f575f1513e3c34ae3f5016aee',
        'test/harnesses/BridgeFundingGasFixture.sol': 'e0c66e1011db568fe1b30f5938b463f7c75ec53b9db0020fe5d91552e1fe9689'}
FILE_LIMIT = 32 * 1024 * 1024
DISK_LIMIT = 512 * 1024 * 1024
STREAM_LIMIT = 8 * 1024 * 1024
RPC_LIMIT = 16 * 1024 * 1024
ACTION_COMMIT = 'dba66c27052e63476d886f22216e119ba7e615bf'
RELEASE_COMMIT = 'b0a9dd9ceda36f63e2326ce530c10e6916f4b8a2'
PREPROCESSED_TEST = 'test/BridgeRecoveryLedger.t.sol'
PREPROCESSED_TEST_SHA256 = 'b241b74a995271b081e874e40152970ce4ccfa8663b854e82097437f455e5911'
RESOURCE_RESERVE = 1024**3  # Experiment headroom, never a protocol/gas limit.
REPLAY_SOURCE_PINS = {
    'contracts/vaults/BridgeFundingReconciler.sol': '08ec9ddd3479f3ded3aa963761a94ed8e7f0ea7e909b2e25b818984bd1f80c56',
    'contracts/vaults/BridgeRecoveryLedger.sol': 'd9c8f5ca1c23d620756b21d7c1b305a1b7a764c895e684b925f2d4812fe5bfa3',
    'lib/openzeppelin-contracts/contracts/utils/math/Math.sol': 'bdfdbe133991c0c78042957ff5cd97167926fcaf6d15664f3835a076cb066457'}


def require(value, message):
    if not value:
        raise ValueError(message)


def digest(raw):
    return hashlib.sha256(raw).hexdigest()


def read_json(path):
    require(path.is_file() and not path.is_symlink(), 'missing/linked evidence: ' + str(path))
    require(path.stat().st_size <= FILE_LIMIT, 'oversized JSON: ' + str(path))
    # Duplicate JSON keys otherwise erase contradictory evidence.
    def unique(items):
        result = {}
        for key, value in items:
            require(key not in result, 'duplicate JSON key')
            result[key] = value
        return result
    return json.loads(path.read_bytes(), object_pairs_hook=unique)


def write_json(path, value):
    raw = (json.dumps(value, sort_keys=True, indent=2) + '\n').encode()
    require(len(raw) <= FILE_LIMIT, 'oversized output')
    with path.open('xb') as handle:
        handle.write(raw)


def hosted_guard(environ=None, cwd=None):
    """Call before spawning, writing, or entering any cleanup path."""
    env = os.environ if environ is None else environ
    here = Path.cwd().resolve() if cwd is None else Path(cwd).resolve()
    require(all(env.get(key) == value for key, value in
                (('CI', 'true'), ('GITHUB_ACTIONS', 'true'),
                 ('RUNNER_ENVIRONMENT', 'github-hosted'))), 'native work requires GitHub-hosted CI')
    workspace = env.get('GITHUB_WORKSPACE', '')
    require(workspace and str(here) == workspace and Path(workspace).resolve() == here,
            'workspace must exactly equal current directory')
    require(re.fullmatch(r'/home/runner/work/([^/]+)/\1', workspace), 'unexpected hosted workspace')
    require(sys.platform == 'linux', 'Linux hosted runner required')
    return here


def claim_evidence(workspace):
    evidence = workspace / '.carry-funding-gas-ci'
    evidence.mkdir()  # Exclusive: a collision never acquires upload ownership.
    with Path(os.environ['GITHUB_OUTPUT']).open('a') as handle:
        handle.write('evidence_owned=true\n')
    return evidence


def tool_identity(path):
    require(path.is_file(), 'tool executable missing')
    result = hashlib.sha256()
    with path.open('rb') as handle:
        for block in iter(lambda: handle.read(1024 * 1024), b''):
            result.update(block)
    return {'path': str(path), 'sha256': result.hexdigest()}


def action_tool(name, home=None):
    # Pinned official action src/index.ts sets os.homedir()/.foundry/bin.
    # Trust: the official action's installation plus recorded identity; these
    # checks do not independently authenticate the publisher's binary bytes.
    require(name in ('forge', 'anvil'), 'unexpected action tool')
    installation = ((Path.home() if home is None else home) / '.foundry').resolve()
    path = (installation / 'bin' / name).resolve(strict=True)
    require(path.is_relative_to(installation) and os.access(path, os.X_OK), 'tool escaped official action installation')
    with path.open('rb') as handle:
        header = handle.read(20)
    require(len(header) == 20 and header[:6] == b'\x7fELF\x02\x01'
            and int.from_bytes(header[18:20], 'little') == 62, 'tool must be x86-64 ELF')
    return tool_identity(path)


def release_identity(name, output):
    lines = output.strip().splitlines()
    require(lines and lines[0] == name + ' Version: 1.5.1-v1.5.1', 'exact Foundry release mismatch')
    require(lines.count('Commit SHA: ' + RELEASE_COMMIT) == 1
            and lines.count('Build Profile: maxperf') == 1, 'exact Foundry release commit/profile mismatch')


def unchanged_tools(tools):
    require({name: action_tool(name) for name in tools} == tools, 'action tool identity changed during native run')


def diagnostic_text(path):
    try:
        with Path(path).open() as handle:
            value = handle.read(8193)
        return value if len(value) <= 8192 else ''
    except (OSError, UnicodeError):
        return ''


def memory_metrics(read=diagnostic_text):
    """Best-effort reads: unavailable stays None, never an invented number."""
    def number(value):
        return int(value) if isinstance(value, str) and re.fullmatch(r'[0-9]{1,20}', value) else None
    match = re.search(r'^MemAvailable:\s+([0-9]{1,20}) kB$', read('/proc/meminfo'), re.M)
    physical = int(match[1]) * 1024 if match else None
    group = None
    for line in read('/proc/self/cgroup').splitlines():
        if line.startswith('0::/') and '..' not in line[3:].split('/'):
            group = '/sys/fs/cgroup' + line[3:].rstrip('/')
            break
    current = number(read(group + '/memory.current').strip()) if group else None
    limit_raw = read(group + '/memory.max').strip() if group else ''
    limit = 'unlimited' if limit_raw == 'max' else number(limit_raw)
    cgroup = limit - current if type(limit) is int and current is not None else None
    events = {}
    for line in read(group + '/memory.events').splitlines() if group else []:
        parts = line.split()
        if len(parts) == 2 and parts[0] in ('low', 'high', 'max', 'oom', 'oom_kill', 'oom_group_kill'):
            value = number(parts[1])
            if value is not None:
                events[parts[0]] = value
    usable = [value for value in (physical, cgroup) if value is not None]
    return {'physical_available_bytes': physical, 'cgroup_current_bytes': current,
            'cgroup_max_bytes': limit, 'cgroup_headroom_bytes': cgroup,
            'cgroup_events': events or None, 'headroom_bytes': min(usable) if usable else None}


def resource_reserve(metrics):
    headroom = metrics['headroom_bytes']
    require(type(headroom) is int, 'resource headroom unavailable: physical and finite cgroup readings unusable')
    require(headroom >= RESOURCE_RESERVE, 'experiment resource reserve below 1 GiB')


def process_memory(child=None):
    try:
        if child is not None:
            require(not child.reaped, 'child reaped')
            child.owned()
        text = diagnostic_text(f'/proc/{os.getpid() if child is None else child.pid}/status')
        result = {}
        for field, key in (('VmRSS', 'rss_kib'), ('VmHWM', 'hwm_kib')):
            match = re.search(r'^' + field + r':\s+([0-9]{1,20}) kB$', text, re.M)
            result[key] = int(match[1]) if match else 'unavailable'
        return result
    except (OSError, ValueError):
        return 'unavailable'


def diagnostic(value):
    # Controlled phase labels and six fixed cgroup counters keep stdout bounded.
    try:
        raw = json.dumps(value, sort_keys=True, separators=(',', ':'))
        if len(raw) > 2048:
            raw = '{"event":"diagnostic-unavailable","reason":"sample exceeded bounded format"}'
        print('CARRY_GAS ' + raw, flush=True)
    except Exception:
        pass  # Diagnostic transport failure must never prevent owned cleanup.


def tree_manifest(root):
    result, size = {}, 0
    for path in sorted(root.rglob('*')):
        require(not path.is_symlink(), 'linked evidence forbidden')
        if path.is_file():
            length = path.stat().st_size
            size += length
            require(length <= FILE_LIMIT and size <= DISK_LIMIT, 'evidence disk budget exceeded')
            result[str(path.relative_to(root))] = {'bytes': length, 'sha256': digest(path.read_bytes())}
    return result


class OwnedChild:
    """Retain the unreaped leader as the ownership anchor until group cleanup.

    Never use Popen.poll/wait: waitid(WNOWAIT) observes without reaping. A zombie
    leader prevents PID reuse while descendants are terminated. Signals require
    an intact parent relationship, group identity and /proc start-time identity.
    """
    def __init__(self, registry, argv, log, cwd, timeout, environ=None):
        self.argv, self.log, self.timeout = list(argv), log, timeout
        self.proc = self.pid = self.start = self.thread = None
        self.reaped = False
        self.error = None
        self.started = time.monotonic()
        # Record partial construction before any native side effect. SIGINT and
        # SIGTERM only record cancellation in native_run; checkpoints raise only
        # after this record has its process/ownership anchor. No mask is inherited.
        registry.append(self)
        self.proc = subprocess.Popen(argv, cwd=cwd, env=environ, stdin=subprocess.DEVNULL,
                                     stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                                     start_new_session=True)
        self.pid = self.proc.pid
        self.start = self.identity()
        self.owned()
        self.thread = threading.Thread(target=self._drain, daemon=True)
        self.thread.start()

    def identity(self):
        raw = Path(f'/proc/{self.pid}/stat').read_text()
        # comm can contain spaces and parentheses; fields start after final ')'.
        parts = raw[raw.rfind(')') + 2:].split()
        return int(parts[1]), int(parts[2]), parts[19]  # ppid, pgrp, starttime

    def owned(self):
        require(not self.reaped, 'ownership lost: leader already reaped')
        require(self.proc is not None and self.pid is not None and self.start is not None,
                'child ownership was not established during construction; cleanup unverified')
        try:
            ident = self.identity()
        except OSError as exc:
            raise ValueError('ownership lost: leader disappeared') from exc
        require(ident == self.start and ident[:2] == (os.getpid(), self.pid), 'child ownership identity changed')

    def _drain(self):
        try:
            total = 0
            with self.log.open('xb') as handle:
                while True:
                    block = os.read(self.proc.stdout.fileno(), 65536)
                    if not block:
                        break
                    total += len(block)
                    require(total <= STREAM_LIMIT, 'child stream budget exceeded')
                    handle.write(block)
        except Exception as exc:
            self.error = str(exc)
        finally:
            self.proc.stdout.close()

    def observed(self):
        self.owned()
        return os.waitid(os.P_PID, self.pid, os.WEXITED | os.WNOHANG | os.WNOWAIT)

    def health(self, running=False):
        require(self.error is None, self.error or 'stream failure')
        require(time.monotonic() - self.started <= self.timeout, 'child deadline exceeded')
        state = self.observed()
        if running:
            require(state is None, 'long-lived child exited')
        return state

    def finish(self, monitor=lambda: None):
        while True:
            monitor()
            state = self.health()
            if state is not None:
                require(state.si_code == os.CLD_EXITED and state.si_status == 0,
                        f'child failed: {self.argv[0]} status={state.si_status}')
                return
            time.sleep(.1)

    def signal_group(self, number):
        self.owned()
        # This is deliberately before waitpid, even when waitid saw a zombie.
        os.killpg(self.pid, number)

    def close(self):
        require(not self.reaped, 'duplicate cleanup')
        self.signal_group(signal.SIGTERM)
        deadline = time.monotonic() + 3
        while self.observed() is None and time.monotonic() < deadline:
            time.sleep(.05)
        # Kill descendants too, even when the leader exited successfully.
        self.signal_group(signal.SIGKILL)
        deadline = time.monotonic() + 3
        while self.group_alive() and time.monotonic() < deadline:
            time.sleep(.05)
        require(not self.group_alive(), 'owned process group survived cleanup')
        _, status = os.waitpid(self.pid, 0)
        self.reaped = True
        self.proc.returncode = os.waitstatus_to_exitcode(status)
        if self.thread is not None and self.thread.ident is not None:
            self.thread.join(timeout=3)
        elif self.proc.stdout is not None:
            self.proc.stdout.close()
        require((self.thread is None or not self.thread.is_alive()) and self.error is None,
                'stream cleanup failed: ' + str(self.error))
        require(not self.group_alive(), 'owned process group survived cleanup')
        return self.proc.returncode

    def group_alive(self):
        # Read-only after reap: never signal a group after its anchor is gone.
        for path in Path('/proc').glob('[0-9]*/stat'):
            try:
                parts = path.read_text().rsplit(')', 1)[1].split()
                if int(parts[2]) == self.pid and parts[0] != 'Z':
                    return True
            except (OSError, ValueError, IndexError):
                continue
        return False


class RPC:
    def __init__(self, url, evidence=None, monitor=lambda: None):
        u = urllib.parse.urlsplit(url)
        require(u.scheme == 'http' and u.hostname == '127.0.0.1' and u.port
                and not u.username and not u.password and not u.query and not u.fragment
                and u.path in ('', '/'), 'only explicit IPv4 loopback RPC permitted')
        self.port, self.serial, self.evidence, self.monitor = u.port, 0, evidence, monitor

    def call(self, method, params=None):
        self.monitor()
        self.serial += 1
        request = {'jsonrpc': '2.0', 'id': self.serial, 'method': method, 'params': params or []}
        conn = http.client.HTTPConnection('127.0.0.1', self.port, timeout=15)
        try:
            conn.request('POST', '/', json.dumps(request), {'Content-Type': 'application/json'})
            response = conn.getresponse()
            require(response.status == 200, 'RPC HTTP status')
            raw = response.read(RPC_LIMIT + 1)
            require(len(raw) <= RPC_LIMIT, 'RPC response budget exceeded')
            result = json.loads(raw)
            require(result.get('jsonrpc') == '2.0' and result.get('id') == self.serial
                    and 'result' in result and 'error' not in result, 'RPC missing/error result')
            if self.evidence:
                write_json(self.evidence / f'{self.serial:06d}.json', {'request': request, 'response': result})
            return result['result']
        finally:
            conn.close()

    def keccak(self, data):
        value = self.call('web3_sha3', ['0x' + data.hex()])
        require(re.fullmatch(r'0x[0-9a-f]{64}', value), 'invalid keccak response')
        return value


def raw_hex(value):
    require(isinstance(value, str) and re.fullmatch(r'0x(?:[0-9a-fA-F]{2})*', value), 'invalid hex')
    return bytes.fromhex(value[2:])


def uint(value):
    require(type(value) is int and 0 <= value < 2**256, 'invalid uint')
    return value.to_bytes(32, 'big')


def quantity(value):
    require(type(value) is int or isinstance(value, str) and re.fullmatch(r'0x[0-9a-fA-F]+', value), 'invalid numeric trace/receipt field')
    result = int(value, 16) if isinstance(value, str) else value
    require(result >= 0, 'negative numeric trace field')
    return result


def replay_parameters(tx, receipt, blocks):
    """Independent builder for supplementary cold-step execution, not validity.

    Alloy1.1.1 block overrides: rpc-types-eth/src/block.rs:635–706. Pinned
    process→ledger-read/Math.mulDiv graph has no blob/beacon/system-state read.
    This does not assert full target-block global-prestate equivalence.
    """
    n = quantity(tx['blockNumber'])
    require(n > 0, 'replay genesis transaction')
    target, parent = blocks[n], blocks[n - 1]
    require(quantity(target['number']) == n and quantity(parent['number']) == n - 1
            and target['parentHash'] == parent['hash'], 'replay parent/height mismatch')
    require(target['transactions'] == [tx['hash']] and quantity(tx['transactionIndex']) == 0
            and quantity(receipt['transactionIndex']) == 0, 'replay multi-transaction/index mismatch')
    require(tx['blockHash'] == receipt['blockHash'] == target['hash']
            and tx['blockNumber'] == receipt['blockNumber'] == target['number']
            and receipt['transactionHash'] == tx['hash'] and quantity(receipt['status']) == 1, 'replay confirmed tuple mismatch')
    require(receipt['from'].lower() == tx['from'].lower() and receipt['to'].lower() == tx['to'].lower()
            and quantity(receipt['type']) == quantity(tx['type'])
            and quantity(receipt['effectiveGasPrice']) == quantity(tx['gasPrice']), 'replay receipt address/type/fee mismatch')
    require(quantity(tx['type']) == 2 and quantity(tx['chainId']) == 31337 and quantity(tx['value']) == 0
            and quantity(tx['nonce']) == n - 1 and tx.get('accessList') == [], 'replay type2/chain/value/nonce/access mismatch')
    require(all(tx.get(key) in (None, []) for key in
                ('authorizationList', 'blobVersionedHashes', 'maxFeePerBlobGas', 'blobs', 'commitments', 'proofs')),
            'replay authorizations/blob fields forbidden')
    require(len(raw_hex(tx['from'])) == len(raw_hex(tx['to'])) == 20, 'replay address width')
    for block in (parent, target):
        require(quantity(block['blobGasUsed']) == quantity(block['excessBlobGas']) == quantity(block['difficulty']) == 0
                and not block.get('withdrawals'), 'unsupported replay blob/difficulty/withdrawal context')
    ancestors = [blocks[i] for i in range(max(0, n - 256), n)]
    for expected, block in zip(range(max(0, n - 256), n), ancestors):
        require(quantity(block['number']) == expected, 'replay BLOCKHASH height mismatch')
    require(all(right['parentHash'] == left['hash'] for left, right in zip(ancestors, ancestors[1:] + [target])),
            'replay BLOCKHASH chain mismatch')
    base, cap, tip = map(quantity, (target['baseFeePerGas'], tx['maxFeePerGas'], tx['maxPriorityFeePerGas']))
    require(base > 0 and cap >= base and cap >= tip and quantity(tx['gasPrice']) == min(cap, base + tip), 'replay fee mismatch')
    require(0 < quantity(receipt['gasUsed']) <= quantity(tx['gas']) <= quantity(target['gasLimit']), 'replay gas bounds')
    require(all(quantity(target[key]) < 2**64 for key in ('number', 'timestamp', 'gasLimit', 'baseFeePerGas'))
            and len(raw_hex(target['miner'])) == 20 and len(raw_hex(target['mixHash'])) == 32, 'replay block environment width')
    call = {key: tx[key] for key in ('from', 'to', 'input', 'gas', 'value', 'nonce',
            'maxFeePerGas', 'maxPriorityFeePerGas', 'type', 'chainId', 'accessList')}
    environment = dict(number=target['number'], difficulty=target['difficulty'], time=target['timestamp'],
                       gasLimit=target['gasLimit'], coinbase=target['miner'], random=target['mixHash'],
                       baseFee=target['baseFeePerGas'], blockHash={str(quantity(b['number'])): b['hash'] for b in ancestors})
    return [call, parent['number'], {'disableStorage': True, 'disableStack': True, 'enableMemory': False,
                                   'enableReturnData': False, 'blockOverrides': environment}]


def address(value):
    raw = raw_hex(value)
    require(len(raw) == 20, 'invalid address')
    return bytes(12) + raw


def abi_type(item):
    kind = item['type']
    return '(' + ','.join(map(abi_type, item['components'])) + ')' + kind[5:] if kind.startswith('tuple') else kind


def decode_words(fields, data):
    """Independent strict decoder; only static fields used by this guardian."""
    pos = 0
    def one(field):
        nonlocal pos
        if field['type'] == 'tuple':
            return {x['name']: one(x) for x in field['components']}
        part = data[pos:pos + 32]
        pos += 32
        require(len(part) == 32, 'short ABI result')
        number = int.from_bytes(part, 'big')
        kind = field['type']
        if kind == 'address':
            require(number < 2**160, 'address padding')
            return '0x' + part[-20:].hex()
        if kind == 'bytes32':
            return '0x' + part.hex()
        if kind == 'bool':
            require(number in (0, 1), 'boolean padding')
            return bool(number)
        require(re.fullmatch(r'uint(?:8|16|32|64|128|256)', kind) and number < 2**int(kind[4:]), 'unsupported/overflow ABI type')
        return number
    result = [one(field) for field in fields]
    require(pos == len(data), 'trailing ABI data')
    return result


class Artifacts:
    def __init__(self, root, rpc):
        self.rpc, self.items, self.hashes = rpc, {}, {}
        for name in NAMES:
            candidates = [p for p in root.rglob(name + '.json') if 'build-info' not in p.parts]
            require(len(candidates) == 1, 'artifact missing/ambiguous: ' + name)
            item = read_json(candidates[0])
            self.items[name] = item
            self.hashes[name] = digest(candidates[0].read_bytes())
            for entry in item['abi']:
                if entry['type'] == 'function':
                    sig = entry['name'] + '(' + ','.join(map(abi_type, entry['inputs'])) + ')'
                    require(item['methodIdentifiers'][sig] == rpc.keccak(sig.encode())[2:10], 'ABI selector changed')

    def data(self, name, method, args=()):
        item = self.items[name]
        entries = [x for x in item['abi'] if x.get('type') == 'function' and x['name'] == method]
        require(len(entries) == 1, 'method absent/ambiguous')
        entry = entries[0]
        require(len(args) == len(entry['inputs']), 'argument count')
        encoded = b''
        for field, arg in zip(entry['inputs'], args):
            require(field['type'] == 'address' or field['type'].startswith('uint'), 'unsupported input')
            encoded += address(arg) if field['type'] == 'address' else uint(arg)
        sig = method + '(' + ','.join(map(abi_type, entry['inputs'])) + ')'
        return '0x' + item['methodIdentifiers'][sig] + encoded.hex(), entry

    def view(self, target, name, method, args=(), block='latest'):
        data, entry = self.data(name, method, args)
        raw = self.rpc.call('eth_call', [{'to': target, 'data': data}, block])
        return decode_words(entry['outputs'], raw_hex(raw))

    def code(self, target, name):
        item = self.items[name]['deployedBytecode']
        actual = raw_hex(self.rpc.call('eth_getCode', [target, 'latest']))
        expected = bytearray(raw_hex(item['object']))
        require(0 < len(actual) == len(expected) <= 24576, 'deployed runtime length')
        masked = bytearray(actual)
        for refs in item.get('immutableReferences', {}).values():
            for ref in refs:
                start, length = ref['start'], ref['length']
                require(length == 32 and 0 <= start <= len(expected) - length, 'invalid immutable reference')
                masked[start:start + length] = expected[start:start + length]
        require(masked == expected, 'runtime differs from fresh artifact')
        return actual


def verify_compiler_source(name, raw, content, config):
    """Bind the exact test-only rewrite observed in hosted run 41472525702.

    This is a reconstruction, never normalization: changing any other byte,
    source path, VM address, artifact target or helper interface must fail.
    """
    if name == PREPROCESSED_TEST:
        require(digest(raw) == PREPROCESSED_TEST_SHA256, 'pinned original preprocessed test changed')
    if raw.decode() == content:
        return None
    require(name == PREPROCESSED_TEST and config.get('dynamic_test_linking') is True,
            'build input differs from checkout outside pinned dynamic-test preprocessing')
    identifiers = re.findall(r'VmContractHelper([0-9]+)', content)
    require(len(identifiers) == 2 and identifiers[0] == identifiers[1]
            and re.fullmatch(r'0|[1-9][0-9]*', identifiers[0]), 'preprocessing helper identity mismatch')
    helper = 'VmContractHelper' + identifiers[0]
    old = '        implementation = new BridgeRecoveryLedger();'
    new = ('        implementation = BridgeRecoveryLedger(payable(' + helper
           + '(0x7109709ECfa91a80626fF3989D68f67F5b1DD12D).deployCode({_artifact: '
           + '"contracts/vaults/BridgeRecoveryLedger.sol:BridgeRecoveryLedger"})));')
    appended = ('\n\n\ninterface ' + helper + ' {\n'
                '    function deployCode(string memory _artifact) external returns (address);\n'
                '    function deployCode(string memory _artifact, bytes32 _salt) external returns (address);\n'
                '    function deployCode(string memory _artifact, bytes memory _args) external returns (address);\n'
                '    function deployCode(string memory _artifact, bytes memory _args, bytes32 _salt) external returns (address);\n'
                '    function deployCode(string memory _artifact, uint256 _value) external returns (address);\n'
                '    function deployCode(string memory _artifact, uint256 _value, bytes32 _salt) external returns (address);\n'
                '    function deployCode(string memory _artifact, bytes memory _args, uint256 _value) external returns (address);\n'
                '    function deployCode(string memory _artifact, bytes memory _args, uint256 _value, bytes32 _salt) external returns (address);\n'
                '    function getCode(string memory _artifact) external returns (bytes memory);\n'
                '}')
    original = raw.decode()
    require(original.count(old) == 1 and content == original.replace(old, new, 1) + appended,
            'compiler preprocessing differs from exact pinned reconstruction')
    return {'identity': 'foundry-v1.5.1-dynamic-test-linking-ledger-setUp-v1',
            'foundry_release_commit': RELEASE_COMMIT, 'source': name, 'helper': helper}


def verify_build(workspace, artifacts, build_info, config):
    """Bind fresh artifacts/ABI/runtime to full compiler input and source closure."""
    require(config['solc'] == '0.8.28' and config['optimizer'] is True
            and config['optimizer_runs'] == 200 and config['via_ir'] is True, 'compiler configuration changed')
    packets = list(build_info.glob('*.json'))
    require(len(packets) == 1, 'one focused build-info packet required')
    packet = read_json(packets[0])
    inp, out = packet['input'], packet['output']
    require(str(packet.get('solcVersion', '')).split('+')[0] == '0.8.28', 'compiler identity missing/changed')
    settings = inp['settings']
    require(settings['optimizer']['enabled'] is True and settings['optimizer']['runs'] == 200
            and settings['viaIR'] is True, 'effective compiler settings changed')
    evm = settings.get('evmVersion')
    require(isinstance(evm, str) and evm and evm == config['evm_version'], 'effective compiler EVM version missing/mismatch')
    require(not any(e['severity'] == 'error' for e in out.get('errors', [])), 'compiler errors')
    sources, compiler_sources, preprocessing = {}, {}, []
    for name, source in inp['sources'].items():
        path = (workspace / name).resolve()
        require(path.is_relative_to(workspace) and path.is_file(), 'source escaped checkout')
        raw = path.read_bytes()
        rewrite = verify_compiler_source(name, raw, source['content'], config)
        if rewrite:
            preprocessing.append(rewrite)
        sources[name] = digest(raw)
        compiler_sources[name] = digest(source['content'].encode())
    require('test/harnesses/BridgeFundingGasFixture.sol' in sources, 'fixture absent from compile closure')
    for name in NAMES:
        paths = list(artifacts.rglob(name + '.json'))
        require(len(paths) == 1, 'fresh artifact missing/duplicate')
        item = read_json(paths[0])
        metadata = item.get('metadata', {})
        if isinstance(metadata, str):
            metadata = json.loads(metadata)
        require(metadata['compiler']['version'].split('+')[0] == '0.8.28', 'artifact compiler mismatch')
        require(metadata['settings']['evmVersion'] == evm, 'artifact compiler EVM mismatch')
        targets = metadata['settings']['compilationTarget']
        require(len(targets) == 1 and list(targets.values()) == [name], 'artifact target mismatch')
        source = next(iter(targets))
        compiled = out['contracts'][source][name]
        require(item['abi'] == compiled['abi'], 'artifact ABI differs from compiler output')
        for artifact_key, compiler_key in (('bytecode', 'bytecode'), ('deployedBytecode', 'deployedBytecode')):
            artifact_code, compiled_code = item[artifact_key], compiled['evm'][compiler_key]
            require(raw_hex(artifact_code['object']) == bytes.fromhex(compiled_code['object']), 'artifact bytecode changed')
            require(artifact_code.get('immutableReferences', {}) == compiled_code.get('immutableReferences', {}), 'immutable references changed')
        if 'methodIdentifiers' not in compiled['evm']:
            # solc omits the selector map for the actual empty vault contract.
            require(not any(entry['type'] == 'function' for entry in item['abi'])
                    and item['methodIdentifiers'] == {}, 'compiler selectors missing for nonempty ABI/map')
        else:
            require(item['methodIdentifiers'] == compiled['evm']['methodIdentifiers'], 'artifact selectors changed')
    return {'solc': packet['solcVersion'], 'compiler_evm_version': evm,
            'settings': settings, 'source_sha256': sources, 'compiler_input_sha256': compiler_sources,
            'preprocessing': preprocessing, 'build_info_sha256': digest(packets[0].read_bytes())}


class Verifier:
    def __init__(self, evidence, artifacts, rpc, genesis):
        self.root, self.rpc, self.art, self.genesis = evidence, rpc, artifacts, genesis
        self.report = read_json(evidence / 'report.json')
        self.envelopes, self.measured, self.trace_keys = {}, [], set()
        self.blocks = {0: genesis}
        self.account = self.report['context']['account']
        self.cursor = 0

    def take(self, label, to, data):
        require(self.cursor < len(self.envelopes), 'missing transaction')
        path, envelope = list(self.envelopes.items())[self.cursor]
        self.cursor += 1
        require(path == f'{self.cursor:05d}-{label}.json', 'transaction plan/order mismatch')
        tx, receipt = envelope['transaction'], envelope['receipt']
        require(tx['from'].lower() == self.account and (tx.get('to') or '').lower() == (to or '').lower()
                and tx['input'].lower() == data.lower(), 'transaction calldata/destination mismatch')
        return path, receipt

    def send(self, target, name, method, args=()):
        data, _ = self.art.data(name, method, args)
        return self.take(method, target, data)

    def view(self, target, name, method, args=(), block='latest'):
        return self.art.view(target, name, method, args, block)

    def deploy(self, name, args=()):
        code = raw_hex(self.art.items[name]['bytecode']['object'])
        raw = code + b''.join(address(x) if isinstance(x, str) else uint(x) for x in args)
        path, receipt = self.take('deploy-' + name, None, '0x' + raw.hex())
        target = receipt['contractAddress'].lower()
        actual = self.art.code(target, name)
        matching = [d for d in self.report['deployments'] if d['receipt'] == path]
        require(len(matching) == 1 and matching[0] == {
            'name': name, 'address': target, 'receipt': path, 'initcode_bytes': len(raw),
            'runtime_bytes': len(actual), 'runtime_sha256': digest(actual)}, 'deployment identity mismatch')
        return target

    def envelopes_live(self):
        paths = sorted(self.root.glob('[0-9][0-9][0-9][0-9][0-9]-*.json'))
        require(paths, 'missing receipts')
        seen = set()
        for nonce, path in enumerate(paths):
            saved = read_json(path)
            tx, receipt = saved['transaction'], saved['receipt']
            h = tx['hash']
            require(h not in seen, 'duplicate transaction receipt')
            seen.add(h)
            require(self.rpc.call('eth_getTransactionByHash', [h]) == tx, 'live transaction changed')
            require(self.rpc.call('eth_getTransactionReceipt', [h]) == receipt, 'live receipt changed')
            require(receipt['transactionHash'] == h and int(receipt['status'], 16) == 1
                    and int(receipt['gasUsed'], 16) > 0, 'receipt missing/failed/gas mismatch')
            require(int(tx['nonce'], 16) == nonce and not tx.get('accessList')
                    and tx['from'].lower() == self.account, 'nonce/access-list/sender mismatch')
            require(tx['blockHash'] == receipt['blockHash'] and tx['blockNumber'] == receipt['blockNumber']
                    and int(receipt['blockNumber'], 16) == nonce + 1
                    and int(receipt['transactionIndex'], 16) == 0, 'transaction block/order mismatch')
            block = self.rpc.call('eth_getBlockByNumber', [receipt['blockNumber'], False])
            require(block['hash'] == receipt['blockHash'] and block['transactions'] == [h], 'canonical block mismatch')
            self.blocks[nonce + 1] = block
            self.envelopes[path.name] = saved
        context = self.report['context']
        count = len(paths)
        require(context['initial_block'] == 0 and context['chain_id'] == 31337
                and context['genesis_hash'] == self.genesis['hash'], 'genesis identity mismatch')
        require(context['final_nonce'] == context['pending_nonce'] == context['final_block'] == count, 'false complete cutoff')
        require(int(self.rpc.call('eth_blockNumber'), 16) == count
                and int(self.rpc.call('eth_getTransactionCount', [self.account, 'pending']), 16) == count,
                'live chain cutoff mismatch')

    def history(self, case, ledger, fixture):
        n, z, k = case['N'], case['Z'], case['K']
        s, current, counts, events, checkpoint, total = n - z, [0] * n, [0] * n, [], 0, 0
        topic = self.rpc.keccak(b'OwnershipChanged(bytes32,uint256,address,uint256,uint256,uint256,uint256,uint256)')
        for method, length in (('setupPre', 2 * n), ('setupPost', (k - 2) * n)):
            for start in range(0, length, 32):
                count = min(32, length - start)
                path, receipt = self.send(fixture, 'BridgeFundingGasFixture', method, (start, count))
                logs = [x for x in receipt['logs'] if x['address'].lower() == ledger and x['topics'][0].lower() == topic]
                require(len(logs) == count, 'accepted history event missing/duplicate')
                for j, log in enumerate(logs, start):
                    i = j // (2 if method == 'setupPre' else k - 2)
                    weight = int(i < s) + int(j % 2 == 0)
                    mutation = self.rpc.keccak(address(fixture) + uint(checkpoint))
                    owner = '0x' + f'{0x100000 + i:040x}'
                    require(log['topics'] == [topic, mutation, '0x' + uint(1).hex(), '0x' + address(owner).hex()], 'history mutation/owner/epoch mismatch')
                    checkpoint += 1
                    next_total = total + weight - current[i]
                    expected = [checkpoint, current[i], weight, total, next_total]
                    require(raw_hex(log['data']) == b''.join(map(uint, expected)), 'history facts mismatch')
                    current[i], total = weight, next_total
                    counts[i] += 1
                    events.append({'checkpoint': checkpoint, 'owner_index': i, 'shares': weight,
                                   'total': total, 'mutation_key': mutation, 'receipt': path})
            if method == 'setupPre':
                self.send(fixture, 'BridgeFundingGasFixture', 'freeze')
        expected_history = {'accepted_events': n * k, 'global_checkpoint_count': n * k,
                            'per_owner_counts': [k] * n, 'pre_lot_checkpoint': 2 * n,
                            'post_lot_records': (k - 2) * n, 'event_evidence_file': f'history-{n}-{z}-{k}.json'}
        require(counts == [k] * n and total == s and case['history'] == expected_history, 'history coverage mismatch')
        require(read_json(self.root / expected_history['event_evidence_file']) == events, 'saved history differs from accepted receipts')
        for method, args, expected in (('ownershipCheckpointCount', (), [n * k]), ('ownershipEpoch', (), [1]),
                                       ('historicalOwnerCount', (), [n]), ('lotHistoricalOwnerCount', (1,), [n]),
                                       ('currentTotalShares', (), [s])):
            require(self.view(ledger, 'BridgeRecoveryLedger', method, args) == expected, 'live history scalar mismatch')
        for i in range(n):
            owner = '0x' + f'{0x100000 + i:040x}'
            for method, args, expected in (('historicalOwnerAt', (i,), [owner]),
                                           ('currentOwnerShares', (owner,), [int(i < s)]),
                                           ('ownerSharesAtLot', (1, owner), [int(i < s)])):
                require(self.view(ledger, 'BridgeRecoveryLedger', method, args) == expected, 'historical owner/zero weight mismatch')

    def progress(self, n, s, source, job, cursor, sealed):
        funding, previous = (s + 1, 0) if job == 1 else (2 * s, s + 1)
        return {'lotId': 1, 'snapshot': {'sourceKey': source, 'ownershipEpoch': 1,
                 'ownershipCheckpointId': 2 * n, 'totalSharesAtCheckpoint': s,
                 'debitedNative': 2 * s, 'fundedNative': funding},
                'historicalOwnerPrefix': n, 'fundedFrom': previous, 'reserveFrom': int(job == 2),
                'cursor': cursor, 'weightSum': min(cursor, s),
                'stagedCreditSum': min(cursor, s), 'isSealed': sealed}

    def case(self, case):
        n, z, k = case['N'], case['Z'], case['K']
        s = n - z
        ledger_name, recon_name = 'BridgeRecoveryLedger', 'BridgeFundingReconciler'
        implementation = self.deploy(ledger_name)
        factory = self.deploy('BridgeRecoveryFactory', (implementation,))
        authority = self.deploy('BridgeRecoveryAuthority')
        vault = self.deploy('BridgeRecoveryVault')
        fixture = self.deploy('BridgeFundingGasFixture', (factory, authority, vault, n, z, k))
        require(case['fixture'] == fixture, 'fixture identity mismatch')
        ledger = self.view(fixture, 'BridgeFundingGasFixture', 'ledger')[0]
        require(case['ledger'] == ledger, 'ledger identity mismatch')
        runtime = bytes.fromhex('363d3d373d3d3d363d73') + raw_hex(implementation) + bytes.fromhex('5af43d82803e903d91602b57fd5bf3')
        require(raw_hex(self.rpc.call('eth_getCode', [ledger, 'latest'])) == runtime, 'clone target/runtime mismatch')
        identity = case['clone_identity']
        creation_path = list(self.envelopes)[self.cursor - 1]
        creation = self.envelopes[creation_path]['receipt']
        require(identity == {'evidence_file': f'clone-{n}-{z}-{k}.json', 'address': ledger,
                 'implementation': implementation, 'implementation_self': implementation,
                 'runtime_hex': '0x' + runtime.hex(), 'runtime_sha256': digest(runtime), 'runtime_bytes': 45,
                 'creation_receipt': creation_path, 'creation_transaction_hash': creation['transactionHash'],
                 'creation_block_hash': creation['blockHash']}, 'clone evidence mismatch')
        require(read_json(self.root / identity['evidence_file']) == identity, 'clone evidence file mismatch')
        for method, expected in (('factory', factory), ('authorized', authority), ('vault', vault),
                                 ('implementationSelf', implementation)):
            require(self.view(ledger, ledger_name, method) == [expected], 'ledger binding mismatch')
        require(self.view(factory, 'BridgeRecoveryFactory', 'bridgeRecoveryLedgerImplementation') == [implementation], 'factory target mismatch')
        self.history(case, ledger, fixture)
        reconciler = self.deploy(recon_name, (ledger,))
        require(case['reconciler'] == reconciler, 'reconciler identity mismatch')
        for method, expected in (('ledger', ledger), ('ledgerFactory', factory), ('vault', vault),
                                 ('authorizedRecorder', authority), ('MAX_OWNERS_PER_CALL', 32), ('jobCount', 2)):
            require(self.view(reconciler, recon_name, method) == [expected], 'reconciler binding/count mismatch')
        source = self.rpc.keccak(b'local-component-gas-loss')
        require(self.view(ledger, ledger_name, 'recoveryLot', (1,)) == [self.progress(n, s, source, 2, n, True)['snapshot']], 'frozen lot mismatch')
        require([j['job_id'] for j in case['jobs']] == [1, 2], 'missing/duplicate jobs')
        for job, candidate in enumerate(case['jobs'], 1):
            funding = s + 1 if job == 1 else 2 * s
            self.send(fixture, 'BridgeFundingGasFixture', 'fundTo', (funding,))
            receipts = []
            path, receipt = self.send(reconciler, recon_name, 'start', (1,))
            receipts.append(path)
            require(self.view(reconciler, recon_name, 'jobProgress', (job,), receipt['blockNumber'])
                    == [self.progress(n, s, source, job, 0, False)], 'start snapshot mismatch')
            for cursor in range(0, n, 32):
                path, receipt = self.send(reconciler, recon_name, 'process', (job, cursor, min(32, n - cursor)))
                receipts.append(path)
                block = receipt['blockNumber']
                require(self.view(reconciler, recon_name, 'jobProgress', (job,), block)
                        == [self.progress(n, s, source, job, cursor + 32, False)], 'page progress mismatch')
                previous, reserve = (0, 0) if job == 1 else (s + 1, 1)
                require(self.view(reconciler, recon_name, 'lotState', (1,), block) == [previous, reserve]
                        and self.view(reconciler, recon_name, 'activeJob', (1,), block) == [job], 'premature sealed state')
                if ((n, z, k, cursor) in ((32, 0, 2, 0), (128, 112, 2, 32), (128, 0, 32, 0))):
                    self.trace_keys.add(((n, z, k), job, cursor, receipt['transactionHash']))
            path, receipt = self.send(reconciler, recon_name, 'seal', (job,))
            receipts.append(path)
            expected = self.progress(n, s, source, job, n, True)
            seal_block = receipt['blockNumber']
            require(self.view(reconciler, recon_name, 'jobProgress', (job,), seal_block) == [expected]
                    and self.view(reconciler, recon_name, 'jobProgress', (job,)) == [expected]
                    and candidate['sealed_progress'] == expected, 'sealed progress mismatch')
            require(self.view(reconciler, recon_name, 'lotState', (1,), seal_block) == [funding, int(job == 1)]
                    and self.view(reconciler, recon_name, 'activeJob', (1,), seal_block) == [0], 'seal-block reserve/active-job mismatch')
            require(candidate['receipts'] == receipts and candidate['transaction_count'] == len(receipts)
                    and candidate['correctness'] == 'passed', 'measured page/receipt coverage mismatch')
            facts = (candidate['funded_from'], candidate['funded_to'], candidate['reserve_from'], candidate['reserve_to'])
            require(facts == ((0, s + 1, 0, 1) if job == 1 else (s + 1, 2 * s, 1, 0)), 'allocation/reserve model mismatch')
            gas = sum(int(self.envelopes[p]['receipt']['gasUsed'], 16) for p in receipts)
            require(candidate['full_prefix_gas'] == gas, 'candidate receipt gas mismatch')
            for i in range(n):
                owner = '0x' + f'{0x100000 + i:040x}'
                weight = int(i < s)
                require(self.view(reconciler, recon_name, 'ownerAllocation', (job, owner), seal_block) == [weight]
                        and self.view(reconciler, recon_name, 'ownerAllocation', (job, owner)) == [weight]
                        and self.view(ledger, ledger_name, 'ownerFundedTarget', (1, owner), seal_block)
                        == [funding * weight // s], 'seal-block owner allocation/target mismatch')
            self.measured.append({'case': [n, z, k], 'job_id': job, 'transaction_count': len(receipts),
                                  'receipt_derived_gas': gas, 'receipts': receipts})
        require(self.view(reconciler, recon_name, 'lotState', (1,)) == [2 * s, 0]
                and self.view(reconciler, recon_name, 'activeJob', (1,)) == [0], 'final reserve/active-job mismatch')
        for i in range(n):
            owner = '0x' + f'{0x100000 + i:040x}'
            require(self.view(ledger, ledger_name, 'ownerFundedTarget', (1, owner)) == [2 * int(i < s)], 'final funded-target persistence mismatch')

    def traces(self):
        traces = self.report['traces']
        require(len(traces) == 6, 'six traces required')
        observed = set()
        for entry in traces:
            key = (tuple(entry['case']), entry['job_id'], entry['cursor'], entry['transaction_hash'])
            require(key in self.trace_keys and key not in observed, 'trace coverage/duplicate mismatch')
            observed.add(key)
            n, z, k = entry['case']
            expected_file = f'trace-{n}-{z}-{k}-job{entry["job_id"]}-cursor{entry["cursor"]}.json'
            require(entry['file'] == expected_file, 'trace file identity mismatch')
            trace = read_json(self.root / expected_file)
            tx = next(x for x in self.envelopes.values() if x['transaction']['hash'] == entry['transaction_hash'])
            receipt = tx['receipt']
            require(entry.get('mode') == 'historical-call' and entry.get('replay_file') == expected_file.removesuffix('.json') + '-replay.json',
                    'fixed supplementary trace mode required')
            bundle = read_json(self.root / entry['replay_file'])
            transaction = tx['transaction']
            params = replay_parameters(transaction, receipt, self.blocks)
            number = quantity(transaction['blockNumber'])
            require(bundle['schema'] == 'carry-funding-historical-call-v1' and bundle['transaction'] == transaction
                    and bundle['receipt'] == receipt and bundle['target_block'] == self.blocks[number]
                    and bundle['parent_block'] == self.blocks[number - 1]
                    and bundle['ancestors'] == [self.blocks[i] for i in range(max(0, number - 256), number)],
                    'supplementary replay provenance differs from primary history')
            exchange = bundle['exchange']
            require(exchange['request'] == {'jsonrpc': '2.0', 'id': exchange['request']['id'], 'method': 'debug_traceCall', 'params': params}
                    and type(exchange['request']['id']) is int and exchange['response'] == {
                        'jsonrpc': '2.0', 'id': exchange['request']['id'], 'result': trace}, 'replay request/response mismatch')
            require(bundle['primary_before'] == bundle['primary_after'] == {
                'latest': self.blocks[number], 'pending_nonce': hex(quantity(transaction['nonce']) + 1)}, 'driver replay changed primary cutoff')
            before = self.live_anchor()
            require(self.rpc.call('debug_traceCall', params) == trace, 'live replay trace changed')
            require(self.live_anchor() == before and self.rpc.call('eth_getTransactionByHash', [transaction['hash']]) == transaction
                    and self.rpc.call('eth_getTransactionReceipt', [transaction['hash']]) == receipt
                    and self.rpc.call('eth_getBlockByNumber', [hex(number), False]) == self.blocks[number]
                    and self.rpc.call('eth_getBlockByNumber', [hex(number - 1), False]) == self.blocks[number - 1],
                    'supplementary replay changed primary history')
            require(trace.get('failed') is False and isinstance(trace.get('structLogs'), list), 'missing/sick trace')
            # debug_traceCall gets gas_used from temporary execution. Equality to
            # actual receipt gas is required but does not establish tx validity.
            require(quantity(trace['gas']) == quantity(receipt['cumulativeGasUsed'])
                    == quantity(receipt['gasUsed']), 'trace/receipt total gas mismatch')
            steps = trace['structLogs']
            require(len(steps) >= 2 and steps[0]['pc'] == 0 and steps[0]['depth'] == 1
                    and steps[-1]['depth'] == 1 and steps[-1]['op'] == 'RETURN', 'truncated/nonterminating process trace')
            returned = trace['returnValue']
            require(isinstance(returned, str), 'trace return bytes missing')
            require(raw_hex(returned if returned.startswith('0x') else '0x' + returned)
                    == uint(entry['cursor'] + 32), 'trace process return value mismatch')
            costs = {}
            previous_depth = 1
            for step in steps:
                require(not step.get('stack') and not step.get('memory') and not step.get('storage'), 'trace payload budget')
                require(type(step['pc']) is int and step['pc'] >= 0 and type(step['depth']) is int
                        and 1 <= step['depth'] <= 1024 and step['depth'] <= previous_depth + 1
                        and isinstance(step['op'], str) and re.fullmatch(r'[A-Z][A-Z0-9_]*', step['op'])
                        and not step.get('error'), 'malformed opcode location/depth/error')
                gas, cost = quantity(step['gas']), quantity(step['gasCost'])
                require(0 <= cost <= gas <= quantity(tx['transaction']['gas']), 'malformed opcode gas')
                previous_depth = step['depth']
                if step.get('op') == 'SLOAD':
                    costs[str(cost)] = costs.get(str(cost), 0) + 1
            require(costs.get('2100', 0) > 0 and entry['sload_costs'] == costs, 'cold SLOAD evidence mismatch')
        require(observed == self.trace_keys and len(observed) == 6, 'missing distinct cold trace')

    def live_anchor(self):
        return {'latest': self.rpc.call('eth_getBlockByNumber', ['latest', False]),
                'pending_nonce': self.rpc.call('eth_getTransactionCount', [self.account, 'pending'])}

    def final_persistence(self):
        """Recheck complete primary owner prefixes and sealed facts after replays."""
        for case in self.report['cases']:
            n, s = case['N'], case['N'] - case['Z']
            ledger, recon = case['ledger'], case['reconciler']
            for method, args, expected in (('ownershipCheckpointCount', (), [n * case['K']]), ('ownershipEpoch', (), [1]),
                    ('historicalOwnerCount', (), [n]), ('lotHistoricalOwnerCount', (1,), [n]), ('currentTotalShares', (), [s])):
                require(self.view(ledger, 'BridgeRecoveryLedger', method, args) == expected, 'post-replay primary history mismatch')
            require(self.view(recon, 'BridgeFundingReconciler', 'lotState', (1,)) == [2 * s, 0]
                    and self.view(recon, 'BridgeFundingReconciler', 'activeJob', (1,)) == [0], 'post-replay sealed state mismatch')
            for job in case['jobs']:
                require(self.view(recon, 'BridgeFundingReconciler', 'jobProgress', (job['job_id'],)) == [job['sealed_progress']], 'post-replay job mutation')
            for i in range(n):
                owner, weight = '0x' + f'{0x100000 + i:040x}', int(i < s)
                for method, args, expected in (('historicalOwnerAt', (i,), [owner]), ('currentOwnerShares', (owner,), [weight]),
                        ('ownerSharesAtLot', (1, owner), [weight]), ('ownerFundedTarget', (1, owner), [2 * weight])):
                    require(self.view(ledger, 'BridgeRecoveryLedger', method, args) == expected, 'post-replay owner history/target mutation')
                for job in (1, 2):
                    require(self.view(recon, 'BridgeFundingReconciler', 'ownerAllocation', (job, owner)) == [weight], 'post-replay owner allocation mutation')

    def run(self):
        r = self.report
        require(r['schema'] == 'carry-funding-component-gas-v1' and r['status'] == 'candidate-complete'
                and r['correctness'] == 'passed' and r.get('trace_mode') == 'historical-call', 'candidate incomplete/mode mismatch')
        require([(c['N'], c['Z'], c['K']) for c in r['cases']] == list(MATRIX), 'missing/duplicate/reordered matrix row')
        require(r['artifacts_sha256'] == self.art.hashes, 'source artifact identity changed')
        require(len(r['deployments']) == 36 and r['deployment_receipts'] == [d['receipt'] for d in r['deployments']], 'deployment coverage mismatch')
        self.envelopes_live()
        require(len({c['ledger'] for c in r['cases']}) == len({c['reconciler'] for c in r['cases']}) == 6, 'cross-case address alias')
        for case in r['cases']:
            self.case(case)
        require(self.cursor == len(self.envelopes), 'unexpected unverified transaction')
        self.traces()
        self.envelopes_live()
        self.final_persistence()
        require(len(self.measured) == 12 and sum(j['transaction_count'] for j in self.measured) == 90, '90 measured transactions required')
        return {'schema': 'carry-funding-gas-ci-acceptance-v1', 'status': 'accepted',
                'jobs': self.measured, 'measured_transactions': 90, 'cold_traces': 6,
                'trace_mode': 'historical-call',
                'cold_step_scope': 'Supplementary execution; not transaction validity or full target global-prestate equivalence.',
                'scope': 'Component gas only; correctness precedes gas. No production or economic conclusion.'}


def native_run():
    workspace = hosted_guard()  # No cleanup, write or subprocess can precede this.
    for path, expected in PINS.items():
        require(digest((workspace / path).read_bytes()) == expected, 'unchanged source pin mismatch: ' + path)
    evidence = claim_evidence(workspace)
    logs = evidence / 'logs'
    logs.mkdir()
    children, cleanup, failure, accepted = [], [], None, None
    accounted_children = set()
    build = evidence / 'build'
    artifacts, info = build / 'artifacts', build / 'build-info'
    rpc_evidence = evidence / 'verification-rpc'
    rpc_evidence.mkdir()
    started = time.monotonic()
    last_disk_check = 0
    last_resource_sample = None
    phase, monitored = 'initialization', {}
    cancelled = []

    def mark(event, label=None):
        nonlocal phase
        try:
            phase = label or event
            diagnostic({'event': event, 'phase': phase, 'elapsed_s': round(time.monotonic() - started, 1)})
        except Exception:
            pass  # Includes allocation failure while constructing the telemetry.

    def budget():
        nonlocal last_disk_check, last_resource_sample
        require(not cancelled, 'lane interrupted by signal ' + str(cancelled))
        now = time.monotonic()
        require(now - started <= 2400, 'lane deadline exceeded')
        metrics = memory_metrics()
        pressure = metrics['headroom_bytes'] is None or metrics['headroom_bytes'] < RESOURCE_RESERVE
        if last_resource_sample is None or now - last_resource_sample >= 5 or pressure:
            diagnostic({'event': 'resources', 'phase': phase, 'elapsed_s': round(now - started, 1),
                        **{key: 'unavailable' if value is None else value for key, value in metrics.items()},
                        'processes': {'parent': process_memory(),
                                      **{name: process_memory(child) for name, child in monitored.items()}}})
            last_resource_sample = now
        resource_reserve(metrics)
        if now - last_disk_check >= 1:
            size = 0
            for path in evidence.rglob('*'):
                require(not path.is_symlink(), 'linked evidence forbidden')
                if path.is_file():
                    length = path.stat().st_size
                    size += length
                    require(length <= FILE_LIMIT and size <= DISK_LIMIT, 'evidence disk budget exceeded')
            last_disk_check = now

    def command(argv, label, timeout=120):
        mark('command-start', label)
        budget()
        child = OwnedChild(children, argv, logs / (label + '.log'), workspace, timeout)
        child.finish(budget)
        code = child.close()
        cleanup.append({'command': label, 'exit': code, 'cleaned': True})
        accounted_children.add(id(child))
        require(code == 0, 'child exit changed during cleanup')
        mark('command-finish', label)
        return (logs / (label + '.log')).read_text()

    def interrupted(number, _frame):
        # Defer cancellation until a checkpoint; construction remains registered
        # and can establish ownership without changing any inherited signal mask.
        cancelled.append(number)

    old_handlers = {s: signal.signal(s, interrupted) for s in (signal.SIGTERM, signal.SIGINT)}
    try:
        mark('initialization')
        budget()
        require(not any(k.startswith('FOUNDRY_') or k.startswith('DAPP_') for k in os.environ), 'compiler environment overrides forbidden')
        tools = {name: action_tool(name) for name in ('forge', 'anvil')}
        forge, anvil = tools['forge']['path'], tools['anvil']['path']
        identity = {'head': command(['git', 'rev-parse', 'HEAD'], 'git-head').strip(),
                    'forge': command([forge, '--version'], 'forge-version').strip(),
                    'anvil': command([anvil, '--version'], 'anvil-version').strip(),
                    'python': sys.version, 'driver_fixture_sha256': PINS}
        for name in tools:
            release_identity(name, identity[name])
        identity['tool_trust'] = {'official_action_commit': ACTION_COMMIT,
                                  'basis': 'Official action installation plus recorded ELF/release identity; no independent binary authentication.'}
        identity['executables'] = dict(tools)
        identity['executables']['python'] = tool_identity(Path(sys.executable).resolve())
        unchanged_tools(tools)
        config = json.loads(command([forge, 'config', '--json'], 'forge-config'))
        write_json(evidence / 'effective-config.json', config)
        command([forge, 'build', 'test/harnesses/BridgeFundingGasFixture.sol', '--force', '--build-info',
                 '--build-info-path', str(info), '--out', str(artifacts), '--cache-path', str(build / 'cache')], 'focused-build', 1200)
        mark('compile-source-binding-start')
        budget()
        provenance = verify_build(workspace, artifacts, info, config)
        require({path: provenance['source_sha256'].get(path) for path in REPLAY_SOURCE_PINS} == REPLAY_SOURCE_PINS,
                'supplementary replay audited call-graph source changed')
        mark('compile-source-binding-complete')
        solc = Path.home() / '.svm/0.8.28/solc-0.8.28'
        identity['executables']['solc'] = tool_identity(solc.resolve())
        identity['solc'] = command([str(solc), '--version'], 'solc-version').strip()
        require('0.8.28' in identity['solc'], 'actual solc identity mismatch')
        identity['build'] = provenance
        identity['supplementary_replay'] = {'source_sha256': REPLAY_SOURCE_PINS,
            'call_graph': 'process -> _openJob/_validateSnapshot/_validateBinding -> ledger storage/binary-search reads; Math.mulDiv pure',
            'scope': 'No blob/beacon/system-contract reads on pinned measured path. Not full target global prestate equivalence or transaction validity.'}
        identity['scoped_diff'] = command(['git', 'diff', '--', *provenance['source_sha256'],
                                            'foundry.toml', 'remappings.txt', *PINS], 'scoped-diff')
        write_json(evidence / 'provenance.json', identity)
        command([sys.executable, 'scripts/carry-funding-gas.py', '--self-test'], 'driver-negative-controls')
        # OS-assigned ephemeral port: inspect the startup nodeInfo after it binds.
        import socket
        with socket.socket() as sock:
            sock.bind(('127.0.0.1', 0))
            port = sock.getsockname()[1]
        unchanged_tools(tools)
        mark('node-start')
        budget()
        node = OwnedChild(children, [anvil, '--host', '127.0.0.1', '--port', str(port), '--chain-id', '31337',
                           '--hardfork', 'prague'], logs / 'anvil.log', workspace, 1800)
        monitored['node'] = node
        def alive():
            budget()
            node.health(running=True)
        rpc = RPC(f'http://127.0.0.1:{port}', rpc_evidence, alive)
        deadline = time.monotonic() + 30
        while True:
            try:
                client = rpc.call('web3_clientVersion')
                break
            except (OSError, http.client.HTTPException):
                require(time.monotonic() < deadline, 'Anvil startup unavailable')
                time.sleep(.1)
        node_info = rpc.call('anvil_nodeInfo')
        require(node_info['hardFork'].lower() == 'prague' and 'anvil' in client.lower(), 'actual node hardfork/client mismatch')
        require(int(rpc.call('eth_chainId'), 16) == 31337 and int(rpc.call('eth_blockNumber'), 16) == 0, 'fresh local chain required')
        genesis = rpc.call('eth_getBlockByNumber', ['0x0', False])
        require(genesis['transactions'] == [], 'genesis not empty')
        accounts = rpc.call('eth_accounts')
        require(accounts and int(rpc.call('eth_getTransactionCount', [accounts[0], 'pending']), 16) == 0, 'fresh account nonce required')
        write_json(evidence / 'node-identity.json', {'argv': node.argv, 'node_info': node_info,
                                                   'genesis': genesis, 'account': accounts[0]})
        mark('node-ready')
        mark('driver-start')
        budget()
        driver = OwnedChild(children, [sys.executable, 'scripts/carry-funding-gas.py', '--rpc-url', f'http://127.0.0.1:{port}',
                             '--artifacts', str(artifacts), '--output', str(evidence / 'candidate'), '--trace-mode', 'historical-call'],
                            logs / 'driver.log', workspace, 1200)
        monitored['driver'] = driver
        driver.finish(alive)
        require(driver.close() == 0, 'driver cleanup status')
        cleanup.append({'command': 'driver', 'exit': 0, 'cleaned': True})
        accounted_children.add(id(driver))
        mark('driver-complete')
        mark('independent-verification-start')
        budget()
        art = Artifacts(artifacts, rpc)
        accepted = Verifier(evidence / 'candidate', art, rpc, genesis).run()
        mark('independent-verification-complete')
        require(rpc.call('anvil_nodeInfo')['hardFork'].lower() == 'prague', 'node hardfork changed')
        require(verify_build(workspace, artifacts, info, config) == provenance, 'build/source changed during run')
        for path, expected in PINS.items():
            require(digest((workspace / path).read_bytes()) == expected, 'source changed during run')
        alive()
        unchanged_tools(tools)
    except BaseException as exc:
        failure = f'{type(exc).__name__}: {exc}'
    finally:
        mark('cleanup-start')
        for child in reversed(children):
            if child.reaped:
                if id(child) not in accounted_children:
                    cleanup.append({'command': child.argv[0], 'cleaned': False,
                                    'error': 'close failed after reap: ' + str(failure)})
                    failure = (failure or '') + '; post-reap cleanup failure'
                # Ownership has ended. Record the error without retrying signals.
            else:
                try:
                    result = child.close()
                    cleanup.append({'command': child.argv[0], 'exit': result, 'cleaned': True})
                except BaseException as exc:
                    cleanup.append({'command': child.argv[0], 'cleaned': False, 'error': str(exc)})
                    failure = (failure or '') + '; cleanup failed: ' + str(exc)
        if cancelled:
            failure = (failure or '') + '; lane cancelled: ' + str(cancelled)
        for s, handler in old_handlers.items():
            signal.signal(s, handler)
        mark('cleanup-complete')
    write_json(evidence / 'cleanup.json', cleanup)
    if not failure:
        try:
            unchanged_tools(tools)  # Final pin check is after all native cleanup.
        except BaseException as exc:
            failure = 'final tool identity check failed: ' + str(exc)
    # A failure never writes an accepted result, even if all gas was collected.
    if failure:
        mark('failure')
        write_json(evidence / 'failure.json', {'status': 'incomplete', 'error': failure})
        raise ValueError(failure)
    require(accepted is not None and all(x['cleaned'] for x in cleanup), 'acceptance/cleanup incomplete')
    mark('acceptance-preparation')
    manifest = tree_manifest(evidence)
    write_json(evidence / 'manifest.json', manifest)
    accepted['manifest_sha256'] = digest((evidence / 'manifest.json').read_bytes())
    write_json(evidence / 'accepted.json', accepted)
    mark('acceptance-written')
    print('Independent component correctness and owned-process cleanup passed; accepted.json written.')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--run', action='store_true', help='GitHub-hosted CI only')
    args = parser.parse_args()
    require(args.run, '--run required; use test-carry-funding-gas-ci.py for pure controls')
    native_run()


if __name__ == '__main__':
    try:
        main()
    except (ValueError, OSError, KeyError, TypeError, http.client.HTTPException) as exc:
        print('INCOMPLETE: ' + str(exc), file=sys.stderr)
        sys.exit(1)
