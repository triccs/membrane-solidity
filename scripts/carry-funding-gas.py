#!/usr/bin/env python3
"""Local component gas evidence; HTTP RPC only. No compiler, node or shell launcher.

Acceptance: six exact histories, independently checked accepted ledger events,
all owner targets, every page budget/cursor, sealed isolation and typed replays.
Gas is recorded only after correctness succeeds; it never decides correctness.
Run --self-test for pure static-ABI, schema and fixture-plan negative controls.
"""
import argparse
import collections
import hashlib
import http.client
import json
import pathlib
import re
import sys
import time
import urllib.parse

MATRIX = ((32, 0, 2), (128, 0, 2), (512, 0, 2),
          (128, 112, 2), (128, 0, 32), (128, 112, 32))
LIMIT = 16 * 1024 * 1024


def need(condition, message):
    if not condition:
        raise ValueError(message)


def unhex(value):
    need(isinstance(value, str) and re.fullmatch(r"0x(?:[0-9a-fA-F]{2})*", value), "invalid hex data")
    return bytes.fromhex(value[2:])


def word(number):
    need(type(number) is int and 0 <= number < 2**256, "uint256 out of range")
    return number.to_bytes(32, 'big')


def clone_runtime(implementation):
    """Exact 45-byte runtime emitted by the vendored Clones.clone(address)."""
    address = unhex(implementation)
    need(len(address) == 20, 'clone implementation address width')
    return bytes.fromhex('363d3d373d3d3d363d73') + address + bytes.fromhex('5af43d82803e903d91602b57fd5bf3')


def canonical(item):
    t = item['type']
    if t == 'tuple':
        return '(' + ','.join(canonical(x) for x in item['components']) + ')'
    need(t in ('address', 'bool', 'bytes32') or re.fullmatch(r'uint(?:8|16|32|64|128|256)', t),
         'unsupported static ABI type: ' + t)
    return t


def encode(items, values):
    need(len(items) == len(values), 'ABI argument count')
    result = b''
    for item, value in zip(items, values):
        t = canonical(item)
        if item['type'] == 'tuple':
            result += encode(item['components'], value)
        elif t == 'address':
            raw = unhex(value)
            need(len(raw) == 20, 'address width')
            result += b'\0' * 12 + raw
        elif t == 'bytes32':
            raw = unhex(value)
            need(len(raw) == 32, 'bytes32 width')
            result += raw
        elif t == 'bool':
            need(type(value) is bool, 'bool type')
            result += word(int(value))
        else:
            bits = int(t[4:])
            need(type(value) is int and 0 <= value < 2**bits, 'uint width')
            result += word(value)
    return result


def decode(items, data):
    def consume(item, offset):
        canonical(item)
        if item['type'] == 'tuple':
            result = {}
            for child in item['components']:
                value, offset = consume(child, offset)
                need(child['name'] and child['name'] not in result, 'unnamed/duplicate tuple field')
                result[child['name']] = value
            return result, offset
        raw = data[offset:offset + 32]
        need(len(raw) == 32, 'short ABI output')
        number = int.from_bytes(raw, 'big')
        t = item['type']
        if t == 'address':
            need(number < 2**160, 'address padding')
            value = '0x' + raw[-20:].hex()
        elif t == 'bytes32':
            value = '0x' + raw.hex()
        elif t == 'bool':
            need(number in (0, 1), 'bool padding')
            value = bool(number)
        else:
            need(number < 2**int(t[4:]), 'uint padding')
            value = number
        return value, offset + 32
    values, offset = [], 0
    for item in items:
        value, offset = consume(item, offset)
        values.append(value)
    need(offset == len(data), 'trailing ABI output')
    return values


class CorrectnessError(ValueError):
    """Observed protocol state disagrees with independent expected facts."""


def correctness(condition, message):
    if not condition:
        raise CorrectnessError(message)


class RpcError(Exception):
    def __init__(self, error):
        super().__init__(str(error))
        self.error = error


class RPC:
    def __init__(self, url):
        u = urllib.parse.urlsplit(url)
        need(u.scheme == 'http' and u.hostname in ('127.0.0.1', 'localhost', '::1')
             and u.port and not u.username and not u.password and not u.query
             and not u.fragment and u.path in ('', '/'), 'RPC must be plain localhost HTTP with explicit port')
        self.conn = http.client.HTTPConnection(u.hostname, u.port, timeout=90)
        self.serial = 0

    def call(self, method, params=None):
        self.serial += 1
        body = json.dumps({'jsonrpc': '2.0', 'id': self.serial, 'method': method, 'params': params or []})
        self.last_exchange = {'request': json.loads(body), 'response': None}
        self.conn.request('POST', '/', body, {'Content-Type': 'application/json'})
        response = self.conn.getresponse()
        need(response.status == 200, 'RPC HTTP status')
        size = response.getheader('Content-Length')
        need(size is None or int(size) <= LIMIT, 'RPC response exceeds 16 MiB')
        raw = response.read(LIMIT + 1)
        need(len(raw) <= LIMIT, 'RPC response exceeds 16 MiB')
        result = json.loads(raw)
        self.last_exchange['response'] = result
        need(result.get('id') == self.serial and result.get('jsonrpc') == '2.0', 'RPC identity mismatch')
        if 'error' in result:
            raise RpcError(result['error'])
        need('result' in result, 'RPC result missing')
        return result['result']

    def hash(self, data):
        value = self.call('web3_sha3', ['0x' + data.hex()])
        need(len(unhex(value)) == 32, 'bad node keccak')
        return value.lower()


class Artifact:
    def __init__(self, root, name, rpc):
        candidates = sorted(root.glob('**/' + name + '.json'))
        candidates = [p for p in candidates if 'build-info' not in p.parts]
        need(len(candidates) == 1, 'expected unique compiled artifact for ' + name)
        raw = candidates[0].read_bytes()
        need(len(raw) <= LIMIT, 'oversized artifact')
        self.sha256 = hashlib.sha256(raw).hexdigest()
        self.name = name
        a = json.loads(raw)
        self.abi = a['abi']
        self.bytecode = unhex(a['bytecode']['object'])
        need(self.bytecode and len(self.bytecode) <= 49152, 'creation code absent/oversized')
        self.methods = {}
        for entry in self.abi:
            if entry['type'] != 'function':
                continue
            # Only the methods we use must be static; unrelated array APIs are ignored.
            try:
                signature = entry['name'] + '(' + ','.join(canonical(x) for x in entry['inputs']) + ')'
            except ValueError:
                continue
            selector = a['methodIdentifiers'].get(signature)
            need(selector == rpc.hash(signature.encode())[2:10], 'method identifier/ABI disagreement')
            need(entry['name'] not in self.methods, 'overload unsupported')
            self.methods[entry['name']] = (selector, entry)
        constructors = [e for e in self.abi if e['type'] == 'constructor']
        self.constructor = constructors[0]['inputs'] if constructors else []

    def data(self, method, args):
        selector, abi = self.methods[method]
        return '0x' + selector + encode(abi['inputs'], args).hex()

    def output(self, method, result):
        return decode(self.methods[method][1]['outputs'], unhex(result))

    def topic(self, name, rpc):
        entries = [x for x in self.abi if x['type'] == 'event' and x['name'] == name]
        need(len(entries) == 1, 'event ABI ambiguous')
        return rpc.hash((name + '(' + ','.join(canonical(x) for x in entries[0]['inputs']) + ')').encode())

    def error(self, name, values, rpc):
        entries = [x for x in self.abi if x['type'] == 'error' and x['name'] == name]
        need(len(entries) == 1, 'error ABI ambiguous')
        entry = entries[0]
        sig = name + '(' + ','.join(canonical(x) for x in entry['inputs']) + ')'
        return rpc.hash(sig.encode())[:10] + encode(entry['inputs'], values).hex()


def planned(n, z, k):
    """Independent record stream: (owner index, next shares), in canonical order."""
    s = n - z
    pre = [(i, w) for i in range(n) for w in ((2, 1) if i < s else (1, 0))]
    post = [(i, (1 if i < s else 0) + (1 if j % 2 == 0 else 0))
            for i in range(n) for j in range(k - 2)]
    return pre, post


def historical_call_params(transaction, receipt, target, parent, ancestors):
    """Supplementary execution only; primary mined facts establish validity.

    Alloy1.1.1 BlockOverrides has no blob/beacon override. The guardian pins the
    measured process/read call graph that does not use unsupported system state.
    Zero blob excess also agrees with pinned revm's historical BlockEnv default.
    """
    q = lambda value: int(value, 16)
    number = q(target['number'])
    need(number > 0 and q(parent['number']) == number - 1 and target['parentHash'] == parent['hash'], 'replay parent identity')
    need(target['transactions'] == [transaction['hash']] and q(transaction['transactionIndex']) == 0
         and q(receipt['transactionIndex']) == 0, 'replay requires one transaction at index zero')
    need(transaction['blockHash'] == receipt['blockHash'] == target['hash']
         and transaction['blockNumber'] == receipt['blockNumber'] == target['number']
         and receipt['transactionHash'] == transaction['hash'] and q(receipt['status']) == 1, 'replay mined identity')
    need(transaction['from'].lower() == receipt['from'].lower() and transaction['to'].lower() == receipt['to'].lower()
         and q(receipt['type']) == q(transaction['type']) and q(receipt['effectiveGasPrice']) == q(transaction['gasPrice']), 'replay receipt tuple')
    need(q(transaction['type']) == 2 and q(transaction['chainId']) == 31337 and q(transaction['value']) == 0
         and q(transaction['nonce']) == number - 1 and transaction.get('accessList') == [], 'replay ordinary type2 tuple')
    for key in ('authorizationList', 'blobVersionedHashes', 'maxFeePerBlobGas', 'blobs', 'commitments', 'proofs'):
        need(transaction.get(key) in (None, []), 'unsupported replay transaction field: ' + key)
    for block in (parent, target):
        need(q(block['blobGasUsed']) == q(block['excessBlobGas']) == q(block['difficulty']) == 0
             and not block.get('withdrawals'), 'unsupported replay block context')
    need([q(b['number']) for b in ancestors] == list(range(max(0, number - 256), number))
         and ancestors[-1] == parent, 'replay exact BLOCKHASH window')
    for left, right in zip(ancestors, ancestors[1:] + [target]):
        need(right['parentHash'] == left['hash'], 'replay ancestor chain')
    fee, tip, base = q(transaction['maxFeePerGas']), q(transaction['maxPriorityFeePerGas']), q(target['baseFeePerGas'])
    need(base > 0 and tip <= fee and fee >= base and q(transaction['gasPrice']) == min(fee, base + tip), 'replay fee identity')
    need(0 < q(receipt['gasUsed']) <= q(transaction['gas']) <= q(target['gasLimit']), 'replay gas bounds')
    for key in ('number', 'timestamp', 'gasLimit', 'baseFeePerGas'):
        need(0 <= q(target[key]) < 2**64, 'replay block field width')
    need(len(unhex(target['miner'])) == 20 and len(unhex(target['mixHash'])) == 32, 'replay block address/random width')
    fields = ('from', 'to', 'input', 'gas', 'value', 'nonce', 'maxFeePerGas', 'maxPriorityFeePerGas', 'type', 'chainId', 'accessList')
    need(len(unhex(transaction['from'])) == len(unhex(transaction['to'])) == 20, 'replay direct address width')
    request = {key: transaction[key] for key in fields}
    overrides = {'number': target['number'], 'difficulty': target['difficulty'], 'time': target['timestamp'],
                 'gasLimit': target['gasLimit'], 'coinbase': target['miner'], 'random': target['mixHash'],
                 'baseFee': target['baseFeePerGas'], 'blockHash': {str(q(b['number'])): b['hash'] for b in ancestors}}
    options = {'disableStorage': True, 'disableStack': True, 'enableMemory': False, 'enableReturnData': False,
               'blockOverrides': overrides}
    return [request, parent['number'], options]


class Runner:
    def __init__(self, args):
        self.rpc = RPC(args.rpc_url)
        self.trace_mode = args.trace_mode
        self.out = pathlib.Path(args.output)
        need(not self.out.exists(), 'output already exists; refusing clobber')
        self.out.mkdir(parents=True)
        self.sequence = 0
        client = self.rpc.call('web3_clientVersion')
        need('anvil' in client.lower(), 'local Anvil required')
        need(int(self.rpc.call('eth_chainId'), 16) == 31337, 'chain id must be 31337')
        need(int(self.rpc.call('eth_blockNumber'), 16) == 0, 'fresh genesis chain required')
        genesis = self.rpc.call('eth_getBlockByNumber', ['0x0', False])
        need(genesis and not genesis['transactions'], 'nonempty genesis')
        accounts = self.rpc.call('eth_accounts')
        need(accounts, 'unlocked local account required')
        self.account = accounts[0].lower()
        need(int(self.rpc.call('eth_getTransactionCount', [self.account, 'latest']), 16) == 0, 'account nonce not fresh')
        self.context = {'chain_id': 31337, 'client': client, 'genesis_hash': genesis['hash'],
                        'initial_block': 0, 'account': self.account}
        root = pathlib.Path(args.artifacts)
        names = ('BridgeRecoveryLedger', 'BridgeRecoveryFactory', 'BridgeRecoveryAuthority',
                 'BridgeRecoveryVault', 'BridgeFundingReconciler', 'BridgeFundingGasFixture')
        self.art = {n: Artifact(root, n, self.rpc) for n in names}
        self.traces = []
        self.deployments = []
        self.nonce = 0

    def save(self, name, value):
        raw = json.dumps(value, sort_keys=True, separators=(',', ':')) + '\n'
        need(len(raw.encode()) <= LIMIT, 'output evidence exceeds 16 MiB')
        with (self.out / name).open('x') as handle:
            handle.write(raw)

    def tx(self, label, to, data):
        params = {'from': self.account, 'data': data, 'gas': hex(15_000_000), 'nonce': hex(self.nonce)}
        if to:
            params['to'] = to
        txhash = self.rpc.call('eth_sendTransaction', [params])
        receipt = None
        deadline = time.monotonic() + 60
        while receipt is None and time.monotonic() < deadline:
            receipt = self.rpc.call('eth_getTransactionReceipt', [txhash])
            if receipt is None:
                time.sleep(.05)
        need(receipt is not None, 'transaction was not mined')
        transaction = self.rpc.call('eth_getTransactionByHash', [txhash])
        need(transaction and receipt['transactionHash'] == txhash == transaction['hash'], 'transaction identity')
        need(transaction['from'].lower() == self.account and transaction['input'].lower() == data.lower(), 'transaction sender/calldata')
        need((transaction.get('to') or '').lower() == (to or '').lower(), 'direct destination mismatch')
        need(not transaction.get('accessList'), 'access list forbidden')
        need(int(transaction['nonce'], 16) == self.nonce, 'nonce mismatch')
        need(int(receipt['status'], 16) == 1, 'mined transaction failed: ' + label)
        need(transaction['blockHash'] == receipt['blockHash'] and transaction['blockNumber'] == receipt['blockNumber'], 'mined block identity')
        self.nonce += 1
        self.sequence += 1
        filename = f'{self.sequence:05d}-{label}.json'
        self.save(filename, {'transaction': transaction, 'receipt': receipt})
        return receipt, filename

    def deploy(self, name, args=()):
        a = self.art[name]
        creation = a.bytecode + encode(a.constructor, args)
        need(len(creation) <= 49152, 'full initcode exceeds EIP3860')
        receipt, evidence = self.tx('deploy-' + name, None, '0x' + creation.hex())
        address = receipt['contractAddress'].lower()
        code = unhex(self.rpc.call('eth_getCode', [address, 'latest']))
        need(0 < len(code) <= 24576, 'deployed runtime absent/exceeds EIP170')
        self.deployments.append({'name': name, 'address': address, 'receipt': evidence,
                                 'initcode_bytes': len(creation), 'runtime_bytes': len(code),
                                 'runtime_sha256': hashlib.sha256(code).hexdigest()})
        return address

    def send(self, address, name, method, *args):
        return self.tx(method, address, self.art[name].data(method, args))

    def view(self, address, name, method, *args):
        a = self.art[name]
        return a.output(method, self.rpc.call('eth_call', [{'from': self.account, 'to': address,
                                                         'data': a.data(method, args)}, 'latest']))

    def revert(self, address, method, args, error, error_args):
        a = self.art['BridgeFundingReconciler']
        expected = a.error(error, error_args, self.rpc).lower()
        try:
            self.view(address, a.name, method, *args)
        except RpcError as exc:
            # Anvil's eth_call returns the complete EVM revert bytes in error.data.
            data = exc.error.get('data')
            need(isinstance(data, str) and re.fullmatch(r'0x[0-9a-fA-F]+', data), 'RPC did not supply typed EVM revert bytes')
            correctness(data.lower() == expected, 'wrong typed revert: ' + str(exc.error))
        else:
            raise CorrectnessError('expected typed revert: ' + error)

    def trace(self, receipt, matrix, job, cursor):
        options = {'disableStorage': True, 'disableStack': True, 'enableMemory': False, 'enableReturnData': False}
        name = 'trace-' + '-'.join(map(str, matrix)) + f'-job{job}-cursor{cursor}.json'
        replay_file = None
        if getattr(self, 'trace_mode', 'transaction') == 'historical-call':
            txhash = receipt['transactionHash']
            transaction = self.rpc.call('eth_getTransactionByHash', [txhash])
            confirmed = self.rpc.call('eth_getTransactionReceipt', [txhash])
            need(confirmed == receipt, 'replay receipt changed')
            target = self.rpc.call('eth_getBlockByNumber', [receipt['blockNumber'], False])
            parent = self.rpc.call('eth_getBlockByHash', [target['parentHash'], False])
            ancestors = [self.rpc.call('eth_getBlockByNumber', [hex(i), False])
                         for i in range(max(0, int(target['number'], 16) - 256), int(target['number'], 16))]
            params = historical_call_params(transaction, confirmed, target, parent, ancestors)
            before = {'latest': self.rpc.call('eth_getBlockByNumber', ['latest', False]),
                      'pending_nonce': self.rpc.call('eth_getTransactionCount', [transaction['from'], 'pending'])}
            need(before == {'latest': target, 'pending_nonce': hex(int(transaction['nonce'], 16) + 1)}, 'replay primary cutoff')
            replay_file = name.removesuffix('.json') + '-replay.json'
            bundle = {'schema': 'carry-funding-historical-call-v1', 'transaction': transaction,
                'receipt': confirmed, 'target_block': target, 'parent_block': parent, 'ancestors': ancestors,
                'primary_before': before, 'primary_after': None,
                'scope': 'Supplementary cold-step execution; not full target prestate equivalence or transaction validity.'}
            try:
                trace = self.rpc.call('debug_traceCall', params)
            except (RpcError, OSError, ValueError, http.client.HTTPException):
                self.save(replay_file, dict(bundle, exchange=self.rpc.last_exchange))
                raise
            exchange = self.rpc.last_exchange
            self.save(name, trace)  # Retain failed replay before any trace validation.
            after = {'latest': self.rpc.call('eth_getBlockByNumber', ['latest', False]),
                     'pending_nonce': self.rpc.call('eth_getTransactionCount', [transaction['from'], 'pending'])}
            self.save(replay_file, dict(bundle, exchange=exchange, primary_after=after))
            need(after == before and self.rpc.call('eth_getTransactionReceipt', [txhash]) == confirmed
                 and self.rpc.call('eth_getBlockByNumber', [target['number'], False]) == target
                 and self.rpc.call('eth_getBlockByNumber', [parent['number'], False]) == parent, 'replay changed primary history')
            replay_gas = int(trace['gas'], 0) if isinstance(trace['gas'], str) else trace['gas']
            need(replay_gas == int(receipt['gasUsed'], 16), 'replay receipt gas')
            returned = trace['returnValue']
            need(unhex(returned if returned.startswith('0x') else '0x' + returned) == word(cursor + 32), 'replay return value')
        else:
            trace = self.rpc.call('debug_traceTransaction', [receipt['transactionHash'], options])
            self.save(name, trace)
        need(isinstance(trace, dict) and trace.get('failed') is False and isinstance(trace.get('structLogs'), list),
             'opcode trace unavailable')
        costs = collections.Counter()
        for step in trace['structLogs']:
            need(not step.get('stack') and not step.get('memory') and not step.get('storage'), 'trace payload options ignored')
            if step.get('op') == 'SLOAD':
                cost = step['gasCost']
                cost = int(cost, 0) if isinstance(cost, str) else cost
                costs[str(cost)] += 1
        need(costs['2100'] > 0, 'trace lacks cold first-touch SLOAD evidence')
        self.traces.append({'file': name, 'transaction_hash': receipt['transactionHash'],
                            'case': list(matrix), 'job_id': job, 'cursor': cursor,
                            'sload_costs': dict(sorted(costs.items())),
                            **({'replay_file': replay_file, 'mode': 'historical-call'} if replay_file else {})})

    def assert_sealed_snapshots(self, reconciler, jobs):
        for old in jobs:
            correctness(self.view(reconciler, 'BridgeFundingReconciler', 'jobProgress', old['job_id'])
                        == [old['sealed_progress']], 'complete earlier sealed job snapshot changed')

    def case(self, n, z, k):
        need = correctness
        ledger_name = 'BridgeRecoveryLedger'
        fixture_name = 'BridgeFundingGasFixture'
        recon_name = 'BridgeFundingReconciler'
        s = n - z
        impl = self.deploy(ledger_name)
        factory = self.deploy('BridgeRecoveryFactory', (impl,))
        authority = self.deploy('BridgeRecoveryAuthority')
        vault = self.deploy('BridgeRecoveryVault')
        fixture = self.deploy(fixture_name, (factory, authority, vault, n, z, k))
        ledger = self.view(fixture, fixture_name, 'ledger')[0]
        runtime = unhex(self.rpc.call('eth_getCode', [ledger, 'latest']))
        need(runtime == clone_runtime(impl), 'clone runtime must exactly target deployed implementation')
        implementation_self = self.view(ledger, ledger_name, 'implementationSelf')[0]
        need(implementation_self == impl, 'clone delegated immutable implementation identity')
        creation = self.deployments[-1]
        need(creation['name'] == fixture_name and creation['address'] == fixture, 'clone creation fixture identity')
        creation_envelope = json.loads((self.out / creation['receipt']).read_text())
        clone_identity = {'evidence_file': f'clone-{n}-{z}-{k}.json', 'address': ledger, 'implementation': impl, 'implementation_self': implementation_self,
                          'runtime_hex': '0x' + runtime.hex(), 'runtime_sha256': hashlib.sha256(runtime).hexdigest(),
                          'runtime_bytes': len(runtime), 'creation_receipt': creation['receipt'],
                          'creation_transaction_hash': creation_envelope['receipt']['transactionHash'],
                          'creation_block_hash': creation_envelope['receipt']['blockHash']}
        self.save(f'clone-{n}-{z}-{k}.json', clone_identity)
        need(self.view(ledger, ledger_name, 'factory') == [factory], 'real factory binding')
        need(self.view(ledger, ledger_name, 'authorized') == [authority], 'real authority binding')
        need(self.view(ledger, ledger_name, 'vault') == [vault], 'real vault binding')
        owners = ['0x' + f'{0x100000 + i:040x}' for i in range(n)]
        pre, post = planned(n, z, k)
        topic = self.art[ledger_name].topic('OwnershipChanged', self.rpc)
        event_records, keys, state, total = [], set(), [0] * n, 0
        counts = [0] * n
        checkpoint = 0
        for method, plan in (('setupPre', pre), ('setupPost', post)):
            for start in range(0, len(plan), 32):
                batch = plan[start:start + 32]
                receipt, evidence = self.send(fixture, fixture_name, method, start, len(batch))
                events = [e for e in receipt['logs'] if e['address'].lower() == ledger
                          and e['topics'][0].lower() == topic]
                need(len(events) == len(batch), 'actual accepted ownership event count')
                for event, (i, weight) in zip(events, batch):
                    checkpoint += 1
                    need(len(event['topics']) == 4 and event['topics'][1] not in keys, 'unique accepted mutation fact')
                    keys.add(event['topics'][1])
                    need(int(event['topics'][2], 16) == 1 and int(event['topics'][3], 16) == int(owners[i], 16), 'ownership event epoch/owner')
                    raw = unhex(event['data'])
                    need(len(raw) == 160, 'ownership event static schema')
                    values = [int.from_bytes(raw[j:j + 32], 'big') for j in range(0, 160, 32)]
                    next_total = total + weight - state[i]
                    need(values == [checkpoint, state[i], weight, total, next_total], 'accepted checkpoint placement/facts')
                    state[i], total = weight, next_total
                    counts[i] += 1
                    event_records.append({'checkpoint': checkpoint, 'owner_index': i, 'shares': weight,
                                          'total': total, 'mutation_key': event['topics'][1], 'receipt': evidence})
            if method == 'setupPre':
                need(total == s and checkpoint == 2 * n, 'pre-lot history model')
                self.send(fixture, fixture_name, 'freeze')
                lot = self.view(ledger, ledger_name, 'recoveryLot', 1)[0]
                need(lot['ownershipCheckpointId'] == 2 * n and lot['ownershipEpoch'] == 1
                     and lot['totalSharesAtCheckpoint'] == s and lot['debitedNative'] == 2 * s
                     and lot['fundedNative'] == 0, 'actual frozen lot facts')
        need(counts == [k] * n and total == s, 'per-owner accepted history length')
        need(self.view(ledger, ledger_name, 'ownershipCheckpointCount') == [n * k], 'public checkpoint count')
        need(self.view(ledger, ledger_name, 'ownershipEpoch') == [1], 'unexpected epoch close')
        need(self.view(ledger, ledger_name, 'historicalOwnerCount') == [n], 'actual historical prefix')
        need(self.view(ledger, ledger_name, 'lotHistoricalOwnerCount', 1) == [n], 'frozen lot prefix')
        need(self.view(ledger, ledger_name, 'currentTotalShares') == [s], 'actual total')
        for i, owner in enumerate(owners):
            need(self.view(ledger, ledger_name, 'historicalOwnerAt', i) == [owner], 'canonical owner order')
            need(self.view(ledger, ledger_name, 'currentOwnerShares', owner) == [state[i]], 'actual current shares')
            need(self.view(ledger, ledger_name, 'ownerSharesAtLot', 1, owner) == [int(i < s)], 'old lot weight changed')
        history_name = f'history-{n}-{z}-{k}.json'
        self.save(history_name, event_records)
        reconciler = self.deploy(recon_name, (ledger,))
        need(self.view(reconciler, recon_name, 'MAX_OWNERS_PER_CALL') == [32], 'page cap drift')
        jobs, cumulative, previous_funding, reserve = [], [0] * n, 0, 0
        for job, funding in enumerate((s + 1, 2 * s), 1):
            self.send(fixture, fixture_name, 'fundTo', funding)
            self.assert_sealed_snapshots(reconciler, jobs)
            target = [funding * int(i < s) // s for i in range(n)]
            delta = [target[i] - previous_funding * int(i < s) // s for i in range(n)]
            need(self.view(reconciler, recon_name, 'jobCount') == [job - 1], 'job isolation')
            receipts = []
            receipt, file = self.send(reconciler, recon_name, 'start', 1)
            receipts.append((receipt, file))
            self.assert_sealed_snapshots(reconciler, jobs)
            self.revert(reconciler, 'ownerAllocation', (job, owners[0]), 'JobNotSealed', (job,))
            self.revert(reconciler, 'seal', (job,), 'IncompleteJob', (job,))
            snapshot = self.view(reconciler, recon_name, 'jobProgress', job)[0]
            expected_lot = dict(lot, fundedNative=funding)
            need(snapshot['snapshot'] == expected_lot and snapshot['lotId'] == 1
                 and snapshot['historicalOwnerPrefix'] == n and snapshot['fundedFrom'] == previous_funding
                 and snapshot['reserveFrom'] == reserve and snapshot['cursor'] == 0
                 and snapshot['weightSum'] == 0 and snapshot['stagedCreditSum'] == 0
                 and snapshot['isSealed'] is False, 'start snapshot')
            for cursor in range(0, n, 32):
                count = min(32, n - cursor)
                receipt, file = self.send(reconciler, recon_name, 'process', job, cursor, count)
                receipts.append((receipt, file))
                self.assert_sealed_snapshots(reconciler, jobs)
                progress = self.view(reconciler, recon_name, 'jobProgress', job)[0]
                end = cursor + count
                expected = dict(snapshot, cursor=end, weightSum=sum(int(i < s) for i in range(end)),
                                stagedCreditSum=sum(delta[:end]))
                need(progress == expected, 'exact page progress/snapshot')
                need(progress['stagedCreditSum'] <= reserve + funding - previous_funding, 'page budget')
                need(self.view(reconciler, recon_name, 'lotState', 1) == [previous_funding, reserve], 'premature sealed state')
                need(self.view(reconciler, recon_name, 'activeJob', 1) == [job], 'active job')
                self.revert(reconciler, 'process', (job, cursor, count), 'UnexpectedCursor', (cursor, end))
                self.revert(reconciler, 'ownerAllocation', (job, owners[end - 1]), 'JobNotSealed', (job,))
                if ((n, z, k) == (32, 0, 2) and cursor == 0
                        or (n, z, k) == (128, 112, 2) and cursor == 32
                        or (n, z, k) == (128, 0, 32) and cursor == 0):
                    self.trace(receipt, (n, z, k), job, cursor)
            receipt, file = self.send(reconciler, recon_name, 'seal', job)
            receipts.append((receipt, file))
            next_reserve = reserve + funding - previous_funding - sum(delta)
            need(self.view(reconciler, recon_name, 'lotState', 1) == [funding, next_reserve], 'sealed lot facts')
            need(self.view(reconciler, recon_name, 'activeJob', 1) == [0], 'seal active job')
            sealed = self.view(reconciler, recon_name, 'jobProgress', job)[0]
            need(sealed == dict(expected, isSealed=True), 'seal mutated staged facts')
            self.assert_sealed_snapshots(reconciler, jobs)
            for i, owner in enumerate(owners):
                need(self.view(reconciler, recon_name, 'ownerAllocation', job, owner) == [delta[i]], 'owner exact allocation delta')
                cumulative[i] += delta[i]
                need(cumulative[i] == target[i], 'owner cumulative product/division oracle')
                need(self.view(ledger, ledger_name, 'ownerFundedTarget', 1, owner) == [target[i]], 'actual ledger target')
                if job == 2:
                    old_delta = (s + 1) * int(i < s) // s
                    need(self.view(reconciler, recon_name, 'ownerAllocation', 1, owner) == [old_delta], 'sealed earlier allocation changed')
            self.revert(reconciler, 'seal', (job,), 'JobAlreadySealed', (job,))
            self.revert(reconciler, 'process', (job, 0, 32), 'JobAlreadySealed', (job,))
            self.revert(reconciler, 'start', (1,), 'NoNewFunding', (1, funding, funding))
            need(next_reserve == (1 if job == 1 else 0), 'independent reserve oracle')
            jobs.append({'kind': 'initialized' if job == 1 else 'catch-up', 'job_id': job,
                         'funded_from': previous_funding, 'funded_to': funding, 'reserve_from': reserve,
                         'reserve_to': next_reserve, 'full_prefix_gas': sum(int(r['gasUsed'], 16) for r, _ in receipts),
                         'transaction_count': len(receipts), 'receipts': [f for _, f in receipts],
                         'correctness': 'passed', 'sealed_progress': sealed})
            self.assert_sealed_snapshots(reconciler, jobs)
            previous_funding, reserve = funding, next_reserve
        return {'N': n, 'Z': z, 'K': k, 'ledger': ledger, 'reconciler': reconciler, 'fixture': fixture,
                'clone_identity': clone_identity,
                'history': {'accepted_events': checkpoint, 'global_checkpoint_count': n * k,
                            'per_owner_counts': counts, 'pre_lot_checkpoint': 2 * n,
                            'post_lot_records': len(post), 'event_evidence_file': history_name}, 'jobs': jobs}

    def run(self):
        cases = []
        for values in MATRIX:
            print('Checking local component case', values, flush=True)
            cases.append(self.case(*values))
            # Each new case must leave all prior sealed components untouched.
            for old in cases:
                self.assert_sealed_snapshots(old['reconciler'], old['jobs'])
                s = old['N'] - old['Z']
                correctness(self.view(old['reconciler'], 'BridgeFundingReconciler', 'lotState', 1) == [2 * s, 0], 'cross-case sealed isolation')
                correctness(self.view(old['ledger'], 'BridgeRecoveryLedger', 'ownershipCheckpointCount') == [old['N'] * old['K']], 'cross-case history isolation')
        self.context.update(final_block=int(self.rpc.call('eth_blockNumber'), 16), final_nonce=self.nonce,
                            pending_nonce=int(self.rpc.call('eth_getTransactionCount', [self.account, 'pending']), 16))
        need(self.context['pending_nonce'] == self.nonce, 'pending transaction cutoff')
        need(len({c['ledger'] for c in cases}) == 6 and len({c['reconciler'] for c in cases}) == 6, 'cross-case address isolation')
        need(len(self.traces) == 6 and len({t['transaction_hash'] for t in self.traces}) == 6,
             'six unique initialized/catch-up opcode trace transactions required')
        report = {'schema': 'carry-funding-component-gas-v1', 'status': 'candidate-complete',
                  'trace_mode': self.trace_mode,
                  'correctness': 'passed', 'context': self.context, 'cases': cases, 'traces': self.traces,
                  'deployment_receipts': [d['receipt'] for d in self.deployments],
                  'deployments': self.deployments,
                  'artifacts_sha256': {n: a.sha256 for n, a in self.art.items()},
                  'scope': 'Local component transaction costs including intrinsic/calldata/refund effects; '
                           'not lender redemption gas, production throughput, custody/payout integration, '
                           'canonical authorization proof or owner cap recommendation.'}
        self.save('report.json', report)
        print('Candidate correctness complete; report.json written. Outer guardian owns acceptance.', flush=True)


def self_test():
    # Criteria: positive ABI roundtrip; malformed encodings rejected; all plans have
    # exact K same-epoch records, correct lot checkpoint and invariant denominator.
    fields = [{'type': 'uint256', 'name': 'x'}, {'type': 'address', 'name': 'a'},
              {'type': 'bool', 'name': 'b'}, {'type': 'bytes32', 'name': 'key'}]
    implementation = '0x' + '12' * 20
    runtime = clone_runtime(implementation)
    need(len(runtime) == 45 and runtime[10:30] == unhex(implementation), 'clone runtime identity control')
    need(runtime.hex() == '363d3d373d3d3d363d73' + '12' * 20 + '5af43d82803e903d91602b57fd5bf3',
         'vendored EIP1167 runtime byte control')
    values = [2**255, '0x' + '12' * 20, True, '0x' + 'ab' * 32]
    need(decode(fields, encode(fields, values)) == values, 'static roundtrip control')
    bad = [(lambda: decode([{'type': 'bool'}], word(2))),
           (lambda: decode([{'type': 'address'}], word(2**160))),
           (lambda: decode([{'type': 'uint8'}], word(256))),
           (lambda: encode([{'type': 'uint256'}], [-1])),
           (lambda: decode(fields, encode(fields, values) + word(0))),
           (lambda: canonical({'type': 'uint256[]'})),
           (lambda: RPC('https://example.com:443')),
           (lambda: clone_runtime('0x1234'))]
    for probe in bad:
        try:
            probe()
        except ValueError:
            pass
        else:
            raise ValueError('negative control did not reject')
    for n, z, k in MATRIX:
        pre, post = planned(n, z, k)
        state, counts = [0] * n, [0] * n
        for seq in (pre, post):
            for i, w in seq:
                state[i] = w
                counts[i] += 1
                need(sum(state) > 0, 'unintended epoch close in plan')
        need(counts == [k] * n and state == [1] * (n-z) + [0] * z, 'history plan control')
        for f in (n-z+1, 2*(n-z)):
            target = [f*w//(n-z) for w in state]
            need(f - sum(target) == (1 if f == n-z+1 else 0), 'oracle control')
    sealed = {'lotId': 1, 'snapshot': {'ownershipCheckpointId': 64, 'fundedNative': 33},
              'historicalOwnerPrefix': 32, 'fundedFrom': 0, 'reserveFrom': 0,
              'cursor': 32, 'weightSum': 32, 'stagedCreditSum': 32, 'isSealed': True}
    class SnapshotProbe:
        def __init__(self, observed):
            self.observed = observed
        def view(self, *unused):
            return [self.observed]
    record = [{'job_id': 1, 'sealed_progress': sealed}]
    Runner.assert_sealed_snapshots(SnapshotProbe(sealed), 'local', record)
    for field, changed in (('snapshot', dict(sealed['snapshot'], ownershipCheckpointId=65)),
                           ('historicalOwnerPrefix', 33), ('fundedFrom', 1), ('reserveFrom', 1),
                           ('cursor', 31), ('weightSum', 31), ('stagedCreditSum', 31), ('isSealed', False)):
        try:
            Runner.assert_sealed_snapshots(SnapshotProbe(dict(sealed, **{field: changed})), 'local', record)
        except CorrectnessError:
            pass
        else:
            raise ValueError('full sealed snapshot negative control failed: ' + field)
    print('Pure controls passed: static ABI, clone runtime, eight rejection controls, '
          'eight sealed snapshot mutation controls, six complete fixture plans.')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--rpc-url')
    parser.add_argument('--artifacts')
    parser.add_argument('--output')
    parser.add_argument('--trace-mode', choices=('transaction', 'historical-call'), default='transaction')
    parser.add_argument('--self-test', action='store_true')
    args = parser.parse_args()
    if args.self_test:
        self_test()
        return
    need(args.rpc_url and args.artifacts and args.output, '--rpc-url --artifacts --output required')
    runner = Runner(args)
    try:
        runner.run()
    except CorrectnessError as exc:
        runner.save('failure.json', {'classification': 'correctness-failure', 'error': str(exc)})
        raise


if __name__ == '__main__':
    try:
        main()
    except CorrectnessError as exc:
        print('CORRECTNESS FAILURE: ' + str(exc), file=sys.stderr)
        sys.exit(2)
    except (ValueError, KeyError, OSError, RpcError, json.JSONDecodeError) as exc:
        print('INCOMPLETE: ' + str(exc), file=sys.stderr)
        sys.exit(1)
