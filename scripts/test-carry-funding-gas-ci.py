#!/usr/bin/env python3
"""Pure guardian controls. No forge/anvil, child process, network or installation.

Synthetic RPC/artifact doubles test the acceptance instrument; they are not
contract execution evidence. Native acceptance is deliberately CI-only.
"""
import copy
import ast
import hashlib
import importlib.util
import io
import json
import os
from pathlib import Path, PurePosixPath
import signal
import sys
import tempfile
import types
import unittest
from unittest.mock import patch

sys.dont_write_bytecode = True
spec = importlib.util.spec_from_file_location('guardian', Path(__file__).with_name('carry-funding-gas-ci.py'))
g = importlib.util.module_from_spec(spec)
spec.loader.exec_module(g)


def h(data):
    # Deliberately synthetic, deterministic keccak stand-in for parser controls.
    return '0x' + hashlib.sha256(data).hexdigest()


def owner(i):
    return '0x' + f'{0x100000 + i:040x}'


class MemoryRoot:
    def __init__(self, files):
        self.files = files

    def __truediv__(self, name):
        return PurePosixPath('candidate') / name

    def glob(self, _pattern):
        return [self / name for name in self.files if name[:5].isdigit()]


class Fixture:
    """Construct independent synthetic chain facts and a driver-shaped packet."""
    def __init__(self):
        self.files, self.transactions, self.receipts, self.blocks, self.views, self.codes = {}, {}, {}, {}, {}, {}
        self.traces, self.nonce, self.next_address = {}, 0, 1
        self.account = '0x' + 'a1' * 20
        self.deployments, self.cases, self.trace_entries = [], [], []
        self.root = MemoryRoot(self.files)
        self.art = FakeArtifacts(self)
        self.genesis = self.header(0, h(b'genesis'), [])
        self.blocks['0x0'] = self.genesis
        for row in g.MATRIX:
            self.case(*row)
        self.report = {'schema': 'carry-funding-component-gas-v1', 'status': 'candidate-complete',
                       'correctness': 'passed', 'trace_mode': 'historical-call', 'cases': self.cases, 'traces': self.trace_entries,
                       'artifacts_sha256': self.art.hashes, 'deployments': self.deployments,
                       'deployment_receipts': [x['receipt'] for x in self.deployments],
                       'context': {'account': self.account, 'chain_id': 31337, 'initial_block': 0,
                                   'genesis_hash': self.genesis['hash'], 'final_nonce': self.nonce,
                                   'pending_nonce': self.nonce, 'final_block': self.nonce}}
        self.files['report.json'] = self.report
        self.rpc = FakeRPC(self)

    def setview(self, target, name, method, args, result, block='latest'):
        self.views[(target, name, method, tuple(args), block)] = copy.deepcopy(result)

    def header(self, number, blockhash, transactions):
        return {'number': hex(number), 'hash': blockhash, 'transactions': transactions,
                'parentHash': self.blocks[hex(number - 1)]['hash'] if number else '0x' + '00' * 32,
                'timestamp': hex(1000 + number), 'gasLimit': hex(30_000_000), 'baseFeePerGas': '0x1',
                'difficulty': '0x0', 'miner': '0x' + '00' * 20, 'mixHash': '0x' + '00' * 32,
                'blobGasUsed': '0x0', 'excessBlobGas': '0x0', 'withdrawals': []}

    def tx(self, label, target, data, logs=None, creation=None):
        nonce = self.nonce
        self.nonce += 1
        txhash, blockhash = h(f'tx{nonce}'.encode()), h(f'block{nonce + 1}'.encode())
        tx = {'hash': txhash, 'from': self.account, 'to': target, 'input': data,
              'nonce': hex(nonce), 'gas': hex(15_000_000), 'accessList': [], 'blockHash': blockhash, 'blockNumber': hex(nonce + 1)}
        tx.update(transactionIndex='0x0', type='0x2', chainId='0x7a69', value='0x0',
                  gasPrice='0x2', maxFeePerGas='0x3', maxPriorityFeePerGas='0x1')
        receipt = {'transactionHash': txhash, 'status': '0x1', 'gasUsed': hex(50000 + nonce), 'cumulativeGasUsed': hex(50000 + nonce),
                   'blockHash': blockhash, 'blockNumber': hex(nonce + 1), 'transactionIndex': '0x0',
                   'contractAddress': creation, 'logs': logs or []}
        receipt.update(**{'from': self.account, 'to': target, 'type': '0x2', 'effectiveGasPrice': '0x2'})
        path = f'{self.nonce:05d}-{label}.json'
        self.files[path] = {'transaction': copy.deepcopy(tx), 'receipt': copy.deepcopy(receipt)}
        self.transactions[txhash], self.receipts[txhash] = tx, receipt
        self.blocks[receipt['blockNumber']] = self.header(nonce + 1, blockhash, [txhash])
        return path, receipt

    def replay_bundle(self, receipt, trace):
        tx = self.transactions[receipt['transactionHash']]
        number = int(tx['blockNumber'], 16)
        target, parent = self.blocks[hex(number)], self.blocks[hex(number - 1)]
        ancestors = [self.blocks[hex(i)] for i in range(max(0, number - 256), number)]
        request = {key: tx[key] for key in ('from', 'to', 'input', 'gas', 'value', 'nonce',
                   'maxFeePerGas', 'maxPriorityFeePerGas', 'type', 'chainId', 'accessList')}
        environment = {'number': target['number'], 'difficulty': '0x0', 'time': target['timestamp'],
                       'gasLimit': target['gasLimit'], 'coinbase': target['miner'], 'random': target['mixHash'],
                       'baseFee': target['baseFeePerGas'], 'blockHash': {str(int(b['number'], 16)): b['hash'] for b in ancestors}}
        params = [request, parent['number'], {'disableStorage': True, 'disableStack': True, 'enableMemory': False,
                                             'enableReturnData': False, 'blockOverrides': environment}]
        anchor = {'latest': target, 'pending_nonce': hex(number)}
        return copy.deepcopy({'schema': 'carry-funding-historical-call-v1', 'transaction': tx, 'receipt': receipt,
                'target_block': target, 'parent_block': parent, 'ancestors': ancestors,
                'exchange': {'request': {'jsonrpc': '2.0', 'id': number, 'method': 'debug_traceCall', 'params': params},
                             'response': {'jsonrpc': '2.0', 'id': number, 'result': trace}},
                'primary_before': anchor, 'primary_after': anchor})

    def send(self, target, name, method, args=(), logs=None):
        return self.tx(method, target, self.art.data(name, method, args)[0], logs)

    def deploy(self, name, args=()):
        target = '0x' + f'{self.next_address:040x}'
        self.next_address += 1
        data = bytes.fromhex('6000') + b''.join(g.address(x) if isinstance(x, str) else g.uint(x) for x in args)
        path, _ = self.tx('deploy-' + name, None, '0x' + data.hex(), creation=target)
        self.codes[target] = b'\x00'
        self.deployments.append({'name': name, 'address': target, 'receipt': path,
                                 'initcode_bytes': len(data), 'runtime_bytes': 1, 'runtime_sha256': g.digest(b'\x00')})
        return target

    @staticmethod
    def progress(n, s, source, job, cursor, sealed):
        before = 0 if job == 1 else s + 1
        after = s + 1 if job == 1 else 2 * s
        weights = [int(i < s) for i in range(n)]
        credits = [after * w // s - before * w // s for w in weights]
        return {'lotId': 1, 'snapshot': {'sourceKey': source, 'ownershipEpoch': 1,
                'ownershipCheckpointId': 2 * n, 'totalSharesAtCheckpoint': s,
                'debitedNative': 2 * s, 'fundedNative': after},
                'historicalOwnerPrefix': n, 'fundedFrom': before, 'reserveFrom': 0 if job == 1 else 1,
                'cursor': cursor, 'weightSum': sum(weights[:cursor]),
                'stagedCreditSum': sum(credits[:cursor]), 'isSealed': sealed}

    def case(self, n, z, k):
        s = n - z
        ln, rn, fn = 'BridgeRecoveryLedger', 'BridgeFundingReconciler', 'BridgeFundingGasFixture'
        impl = self.deploy(ln)
        factory = self.deploy('BridgeRecoveryFactory', (impl,))
        authority = self.deploy('BridgeRecoveryAuthority')
        vault = self.deploy('BridgeRecoveryVault')
        fixture = self.deploy(fn, (factory, authority, vault, n, z, k))
        create_path = f'{self.nonce:05d}-deploy-{fn}.json'
        create_receipt = self.files[create_path]['receipt']
        ledger = '0x' + f'{self.next_address:040x}'
        self.next_address += 1
        runtime = bytes.fromhex('363d3d373d3d3d363d73') + g.raw_hex(impl) + bytes.fromhex('5af43d82803e903d91602b57fd5bf3')
        self.codes[ledger] = runtime
        clone = {'evidence_file': f'clone-{n}-{z}-{k}.json', 'address': ledger, 'implementation': impl,
                 'implementation_self': impl, 'runtime_hex': '0x' + runtime.hex(),
                 'runtime_sha256': g.digest(runtime), 'runtime_bytes': 45, 'creation_receipt': create_path,
                 'creation_transaction_hash': create_receipt['transactionHash'], 'creation_block_hash': create_receipt['blockHash']}
        self.files[clone['evidence_file']] = clone
        self.setview(fixture, fn, 'ledger', (), [ledger])
        for method, val in (('factory', factory), ('authorized', authority), ('vault', vault), ('implementationSelf', impl)):
            self.setview(ledger, ln, method, (), [val])
        self.setview(factory, 'BridgeRecoveryFactory', 'bridgeRecoveryLedgerImplementation', (), [impl])
        history, state, total, checkpoint = [], [0] * n, 0, 0
        topic = h(b'OwnershipChanged(bytes32,uint256,address,uint256,uint256,uint256,uint256,uint256)')
        # Enumerate complete per-owner histories, not a last-record approximation.
        records = [('setupPre', [(i, w) for i in range(n) for w in (int(i < s) + 1, int(i < s))]),
                   ('setupPost', [(i, int(i < s) + int(j % 2 == 0)) for i in range(n) for j in range(k - 2)])]
        for method, stream in records:
            for start in range(0, len(stream), 32):
                logs, accepted = [], []
                for i, weight in stream[start:start + 32]:
                    key = h(g.address(fixture) + g.uint(checkpoint))
                    checkpoint += 1
                    next_total = total + weight - state[i]
                    logs.append({'address': ledger, 'topics': [topic, key, '0x' + g.uint(1).hex(), '0x' + g.address(owner(i)).hex()],
                                 'data': '0x' + b''.join(g.uint(x) for x in (checkpoint, state[i], weight, total, next_total)).hex()})
                    accepted.append({'checkpoint': checkpoint, 'owner_index': i, 'shares': weight, 'total': next_total, 'mutation_key': key})
                    state[i], total = weight, next_total
                path, _ = self.send(fixture, fn, method, (start, len(logs)), logs)
                history.extend(dict(x, receipt=path) for x in accepted)
            if method == 'setupPre':
                self.send(fixture, fn, 'freeze')
        history_name = f'history-{n}-{z}-{k}.json'
        self.files[history_name] = history
        for method, args, result in (('ownershipCheckpointCount', (), [n * k]), ('ownershipEpoch', (), [1]),
                                     ('historicalOwnerCount', (), [n]), ('lotHistoricalOwnerCount', (1,), [n]), ('currentTotalShares', (), [s])):
            self.setview(ledger, ln, method, args, result)
        for i in range(n):
            self.setview(ledger, ln, 'historicalOwnerAt', (i,), [owner(i)])
            self.setview(ledger, ln, 'currentOwnerShares', (owner(i),), [state[i]])
            self.setview(ledger, ln, 'ownerSharesAtLot', (1, owner(i)), [int(i < s)])
            self.setview(ledger, ln, 'ownerFundedTarget', (1, owner(i)), [2 * int(i < s)])
        recon = self.deploy(rn, (ledger,))
        for method, result in (('ledger', ledger), ('ledgerFactory', factory), ('vault', vault),
                               ('authorizedRecorder', authority), ('MAX_OWNERS_PER_CALL', 32), ('jobCount', 2)):
            self.setview(recon, rn, method, (), [result])
        source, jobs = h(b'local-component-gas-loss'), []
        self.setview(ledger, ln, 'recoveryLot', (1,), [self.progress(n, s, source, 2, n, True)['snapshot']])
        for job in (1, 2):
            funding = s + 1 if job == 1 else 2 * s
            self.send(fixture, fn, 'fundTo', (funding,))
            measured = []
            path, receipt = self.send(recon, rn, 'start', (1,))
            measured.append(path)
            self.setview(recon, rn, 'jobProgress', (job,), [self.progress(n, s, source, job, 0, False)], receipt['blockNumber'])
            for cursor in range(0, n, 32):
                path, receipt = self.send(recon, rn, 'process', (job, cursor, min(32, n - cursor)))
                measured.append(path)
                block = receipt['blockNumber']
                self.setview(recon, rn, 'jobProgress', (job,), [self.progress(n, s, source, job, cursor + 32, False)], block)
                self.setview(recon, rn, 'lotState', (1,), [0, 0] if job == 1 else [s + 1, 1], block)
                self.setview(recon, rn, 'activeJob', (1,), [job], block)
                if (n, z, k, cursor) in ((32, 0, 2, 0), (128, 112, 2, 32), (128, 0, 32, 0)):
                    file = f'trace-{n}-{z}-{k}-job{job}-cursor{cursor}.json'
                    trace = {'failed': False, 'gas': int(receipt['gasUsed'], 16),
                             'returnValue': '0x' + g.uint(cursor + 32).hex(),
                             'structLogs': [
                                 {'pc': 0, 'depth': 1, 'op': 'PUSH1', 'gas': 14_978_000, 'gasCost': 3},
                                 {'pc': 2, 'depth': 1, 'op': 'SLOAD', 'gas': 14_977_997, 'gasCost': 2100},
                                 {'pc': 3, 'depth': 1, 'op': 'PUSH1', 'gas': 14_975_897, 'gasCost': 3},
                                 {'pc': 5, 'depth': 1, 'op': 'MSTORE', 'gas': 14_975_894, 'gasCost': 3},
                                 {'pc': 6, 'depth': 1, 'op': 'RETURN', 'gas': 14_975_891, 'gasCost': 0}]}
                    self.files[file] = trace
                    self.traces[receipt['transactionHash']] = copy.deepcopy(trace)
                    replay_file = file.removesuffix('.json') + '-replay.json'
                    self.files[replay_file] = self.replay_bundle(receipt, trace)
                    self.trace_entries.append({'case': [n, z, k], 'job_id': job, 'cursor': cursor,
                                               'transaction_hash': receipt['transactionHash'], 'file': file, 'sload_costs': {'2100': 1},
                                               'mode': 'historical-call', 'replay_file': replay_file})
            path, seal_receipt = self.send(recon, rn, 'seal', (job,))
            measured.append(path)
            progress = self.progress(n, s, source, job, n, True)
            self.setview(recon, rn, 'jobProgress', (job,), [progress])
            seal_block = seal_receipt['blockNumber']
            self.setview(recon, rn, 'jobProgress', (job,), [progress], seal_block)
            self.setview(recon, rn, 'lotState', (1,), [funding, int(job == 1)], seal_block)
            self.setview(recon, rn, 'activeJob', (1,), [0], seal_block)
            for i in range(n):
                self.setview(recon, rn, 'ownerAllocation', (job, owner(i)), [int(i < s)])
                self.setview(recon, rn, 'ownerAllocation', (job, owner(i)), [int(i < s)], seal_block)
                self.setview(ledger, ln, 'ownerFundedTarget', (1, owner(i)), [funding * int(i < s) // s], seal_block)
            jobs.append({'job_id': job, 'funded_from': 0 if job == 1 else s + 1, 'funded_to': funding,
                         'reserve_from': 0 if job == 1 else 1, 'reserve_to': 1 if job == 1 else 0,
                         'transaction_count': len(measured), 'receipts': measured, 'correctness': 'passed',
                         'sealed_progress': progress,
                         'full_prefix_gas': sum(int(self.files[x]['receipt']['gasUsed'], 16) for x in measured)})
        self.setview(recon, rn, 'lotState', (1,), [2 * s, 0])
        self.setview(recon, rn, 'activeJob', (1,), [0])
        self.cases.append({'N': n, 'Z': z, 'K': k, 'ledger': ledger, 'reconciler': recon, 'fixture': fixture,
                           'clone_identity': clone, 'jobs': jobs,
                           'history': {'accepted_events': n * k, 'global_checkpoint_count': n * k,
                                       'per_owner_counts': [k] * n, 'pre_lot_checkpoint': 2 * n,
                                       'post_lot_records': (k - 2) * n, 'event_evidence_file': history_name}})

    def run(self):
        def read(path):
            return copy.deepcopy(self.files[path.name])
        with patch.object(g, 'read_json', read):
            return g.Verifier(self.root, self.art, self.rpc, self.genesis).run()


class FakeArtifacts:
    def __init__(self, fixture):
        self.fixture = fixture
        self.items = {name: {'bytecode': {'object': '0x6000'}} for name in g.NAMES}
        self.hashes = {name: g.digest(name.encode()) for name in g.NAMES}

    def data(self, name, method, args=()):
        encoded = b''.join(g.address(x) if isinstance(x, str) else g.uint(x) for x in args)
        return h((name + '.' + method).encode())[:10] + encoded.hex(), {}

    def code(self, target, _name):
        return self.fixture.codes[target]

    def view(self, target, name, method, args=(), block='latest'):
        return copy.deepcopy(self.fixture.views[(target, name, method, tuple(args), block)])


class FakeRPC:
    def __init__(self, fixture):
        self.f = fixture

    def keccak(self, data):
        return h(data)

    def call(self, method, params=None):
        p = params or []
        result = {'eth_getTransactionByHash': lambda: self.f.transactions.get(p[0]),
                  'eth_getTransactionReceipt': lambda: self.f.receipts.get(p[0]),
                  'eth_getBlockByNumber': lambda: self.f.blocks[hex(self.f.nonce) if p[0] == 'latest' else p[0]],
                  'eth_getCode': lambda: '0x' + self.f.codes[p[0]].hex(),
                  'eth_blockNumber': lambda: hex(self.f.nonce),
                  'eth_getTransactionCount': lambda: hex(self.f.nonce),
                  'debug_traceTransaction': lambda: self.f.traces[p[0]],
                  'debug_traceCall': lambda: self.f.traces[next(e['transaction_hash'] for e in self.f.trace_entries
                      if self.f.files[e['replay_file']]['exchange']['request']['params'] == p)]}[method]()
        return copy.deepcopy(result)


class AcceptanceControls(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.baseline = Fixture()

    def setUp(self):
        self.f = copy.deepcopy(self.baseline)

    def reject(self):
        with self.assertRaises((ValueError, KeyError, TypeError)):
            self.f.run()

    def test_complete_control(self):
        result = self.f.run()
        self.assertEqual(result['measured_transactions'], 90)
        self.assertEqual(result['cold_traces'], 6)
        self.assertEqual(len(result['jobs']), 12)
        self.assertEqual(sum(j['transaction_count'] - 2 for j in result['jobs']), 66)

    def test_missing_and_duplicate_rows(self):
        for cases in (self.f.cases[:-1], [self.f.cases[0]] + self.f.cases[1:-1] + [self.f.cases[0]]):
            self.f.report['cases'] = cases
            self.reject()

    def test_missing_and_duplicate_jobs(self):
        for jobs in ([self.f.cases[0]['jobs'][0]], [self.f.cases[0]['jobs'][0]] * 2):
            self.f.cases[0]['jobs'] = jobs
            self.reject()

    def test_missing_and_duplicate_pages(self):
        receipts = self.f.cases[1]['jobs'][0]['receipts']
        receipts[2] = receipts[1]
        self.reject()

    def test_missing_page(self):
        self.f.cases[0]['jobs'][0]['receipts'].pop(1)
        self.reject()

    def test_missing_receipt(self):
        self.f.files.pop(self.f.cases[0]['jobs'][0]['receipts'][0])
        self.reject()

    def test_duplicate_receipt(self):
        first = next(k for k in self.f.files if k[:5].isdigit())
        self.f.files['99999-duplicate.json'] = copy.deepcopy(self.f.files[first])
        self.reject()

    def test_missing_and_duplicate_traces(self):
        original = self.f.report['traces']
        for traces in (original[:-1], original[:-1] + [original[0]]):
            self.f.report['traces'] = traces
            self.reject()

    def test_changed_source_artifact(self):
        self.f.report['artifacts_sha256'] = dict(self.f.art.hashes, BridgeRecoveryLedger='changed')
        self.reject()

    def measured(self):
        return self.f.files[self.f.cases[0]['jobs'][0]['receipts'][1]]

    def test_changed_receipt_gas(self):
        self.measured()['receipt']['gasUsed'] = '0x1'
        self.reject()

    def test_changed_candidate_gas(self):
        self.f.cases[0]['jobs'][0]['full_prefix_gas'] += 1
        self.reject()

    def test_changed_calldata_even_if_node_and_packet_agree(self):
        envelope = self.measured()
        envelope['transaction']['input'] = '0xdeadbeef'
        self.f.transactions[envelope['transaction']['hash']]['input'] = '0xdeadbeef'
        self.reject()

    def test_failed_status_even_if_node_and_packet_agree(self):
        envelope = self.measured()
        envelope['receipt']['status'] = '0x0'
        self.f.receipts[envelope['transaction']['hash']]['status'] = '0x0'
        self.reject()

    def test_wrong_destination_even_if_node_and_packet_agree(self):
        envelope = self.measured()
        envelope['transaction']['to'] = owner(999)
        self.f.transactions[envelope['transaction']['hash']]['to'] = owner(999)
        self.reject()

    def test_access_list_even_if_node_and_packet_agree(self):
        envelope = self.measured()
        envelope['transaction']['accessList'] = [{'address': owner(0), 'storageKeys': []}]
        self.f.transactions[envelope['transaction']['hash']]['accessList'] = envelope['transaction']['accessList']
        self.reject()

    def test_nonce_order_even_if_node_and_packet_agree(self):
        envelope = self.measured()
        envelope['transaction']['nonce'] = '0x0'
        self.f.transactions[envelope['transaction']['hash']]['nonce'] = '0x0'
        self.reject()

    def test_wrong_clone(self):
        self.f.codes[self.f.cases[0]['ledger']] = b'\x00' * 45
        self.reject()

    def test_changed_deployment_runtime(self):
        address_ = self.f.deployments[0]['address']
        self.f.codes[address_] = b'\xff'
        self.reject()

    def test_allocation_mismatch(self):
        case = self.f.cases[3]
        self.f.views[(case['reconciler'], 'BridgeFundingReconciler', 'ownerAllocation', (1, owner(127)), 'latest')] = [1]
        self.reject()

    def test_reserve_mismatch(self):
        case = self.f.cases[0]
        self.f.views[(case['reconciler'], 'BridgeFundingReconciler', 'lotState', (1,), 'latest')] = [64, 1]
        self.reject()

    def test_history_mismatch_in_middle_not_just_tail(self):
        self.f.files[self.f.cases[-1]['history']['event_evidence_file']][700]['shares'] += 1
        self.reject()

    def test_historical_zero_weight_mismatch(self):
        case = self.f.cases[3]
        self.f.views[(case['ledger'], 'BridgeRecoveryLedger', 'ownerSharesAtLot', (1, owner(127)), 'latest')] = [1]
        self.reject()

    def test_page_progress_mismatch(self):
        case = self.f.cases[0]
        page = self.f.files[case['jobs'][0]['receipts'][1]]['receipt']
        key = (case['reconciler'], 'BridgeFundingReconciler', 'jobProgress', (1,), page['blockNumber'])
        self.f.views[key][0]['cursor'] = 0
        self.reject()

    def test_false_complete(self):
        self.f.report['context']['final_nonce'] -= 1
        self.reject()

    def test_each_first_seal_fact_rejected_when_latest_is_correct(self):
        # Each mutation affects only the first seal's historical block; catch-up
        # and latest state retain their independently constructed correct facts.
        for method in ('jobProgress', 'ownerAllocation', 'ownerFundedTarget', 'lotState', 'activeJob'):
            with self.subTest(method=method):
                self.f = copy.deepcopy(self.baseline)
                case = self.f.cases[0]
                block = self.f.files[case['jobs'][0]['receipts'][-1]]['receipt']['blockNumber']
                ledger = method == 'ownerFundedTarget'
                target = case['ledger'] if ledger else case['reconciler']
                name = 'BridgeRecoveryLedger' if ledger else 'BridgeFundingReconciler'
                args = (1, owner(0)) if method in ('ownerAllocation', 'ownerFundedTarget') else (1,)
                key = (target, name, method, args, block)
                latest = copy.deepcopy(self.f.views[(target, name, method, args, 'latest')])
                if method == 'jobProgress':
                    self.f.views[key][0]['stagedCreditSum'] -= 1
                else:
                    self.f.views[key][0] += 1
                self.assertEqual(self.f.views[(target, name, method, args, 'latest')], latest)
                self.reject()

    def test_final_funded_target_persistence(self):
        case = self.f.cases[0]
        self.f.views[(case['ledger'], 'BridgeRecoveryLedger', 'ownerFundedTarget', (1, owner(0)), 'latest')] = [1]
        self.reject()

    def mutate_trace(self, mutation):
        entry = self.f.trace_entries[0]
        mutation(self.f.files[entry['file']])
        self.f.traces[entry['transaction_hash']] = copy.deepcopy(self.f.files[entry['file']])
        self.f.files[entry['replay_file']]['exchange']['response']['result'] = copy.deepcopy(self.f.files[entry['file']])

    def test_singleton_unlocated_and_truncated_trace(self):
        self.mutate_trace(lambda t: t.update(structLogs=[{'op': 'SLOAD', 'gasCost': 2100}]))
        self.reject()

    def test_missing_successful_termination(self):
        self.mutate_trace(lambda t: t['structLogs'].pop())
        self.reject()

    def test_nested_return_is_not_root_termination(self):
        self.mutate_trace(lambda t: t['structLogs'][-1].update(depth=2))
        self.reject()

    def test_trace_total_gas(self):
        self.mutate_trace(lambda t: t.update(gas=t['gas'] + 1))
        self.reject()

    def test_trace_process_return(self):
        self.mutate_trace(lambda t: t.update(returnValue='0x' + g.uint(0).hex()))
        self.reject()

    def test_each_malformed_step_field(self):
        for field, value in (('pc', -1), ('depth', 0), ('depth', 3), ('gas', -1),
                             ('gasCost', 15_000_001), ('op', ''), ('error', 'out of gas')):
            with self.subTest(field=field, value=value):
                self.f = copy.deepcopy(self.baseline)
                self.mutate_trace(lambda t: t['structLogs'][1].update({field: value}))
                self.reject()

    def test_missing_cold_sload(self):
        entry = self.f.trace_entries[0]
        self.f.files[entry['file']]['structLogs'][1]['gasCost'] = 100
        self.f.traces[entry['transaction_hash']]['structLogs'][1]['gasCost'] = 100
        entry['sload_costs'] = {'100': 1}
        self.f.files[entry['replay_file']]['exchange']['response']['result'] = copy.deepcopy(self.f.files[entry['file']])
        self.reject()

    def test_unavailable_rpc(self):
        with patch.object(self.f.rpc, 'call', side_effect=OSError('unavailable')):
            with self.assertRaises(OSError):
                self.f.run()


class BuildControls(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name).resolve()
        self.artifacts, self.info = self.root / 'artifacts', self.root / 'info'
        self.artifacts.mkdir()
        self.info.mkdir()
        source = self.root / 'test/harnesses/BridgeFundingGasFixture.sol'
        source.parent.mkdir(parents=True)
        source.write_text('synthetic source\n')
        self.source = 'test/harnesses/BridgeFundingGasFixture.sol'
        settings = {'optimizer': {'enabled': True, 'runs': 200}, 'viaIR': True, 'evmVersion': 'cancun'}
        contracts = {}
        for name in g.NAMES:
            artifact = {'abi': [], 'metadata': {'compiler': {'version': '0.8.28+commit.test'},
                        'settings': {'evmVersion': 'cancun', 'compilationTarget': {self.source: name}}},
                        'bytecode': {'object': '0x6000'}, 'deployedBytecode': {'object': '0x00'}, 'methodIdentifiers': {}}
            g.write_json(self.artifacts / (name + '.json'), artifact)
            contracts[name] = {'abi': [], 'evm': {'bytecode': {'object': '6000'},
                                                'deployedBytecode': {'object': '00'}, 'methodIdentifiers': {}}}
        self.packet = {'solcVersion': '0.8.28', 'input': {'settings': settings,
                       'sources': {self.source: {'content': 'synthetic source\n'}}}, 'output': {'contracts': {self.source: contracts}}}
        self.config = {'solc': '0.8.28', 'optimizer': True, 'optimizer_runs': 200, 'via_ir': True, 'evm_version': 'cancun'}

    def run_build(self):
        path = self.info / 'packet.json'
        if path.exists():
            path.unlink()
        g.write_json(path, self.packet)
        return g.verify_build(self.root, self.artifacts, self.info, self.config)

    def test_compiler_evm_is_recorded_separately_from_prague_node(self):
        self.assertEqual(self.run_build()['compiler_evm_version'], 'cancun')

    def test_changed_source(self):
        (self.root / self.source).write_text('changed')
        with self.assertRaises(ValueError):
            self.run_build()

    def test_changed_abi(self):
        self.packet['output']['contracts'][self.source][g.NAMES[0]]['abi'] = [{'type': 'error', 'name': 'Changed', 'inputs': []}]
        with self.assertRaises(ValueError):
            self.run_build()

    def test_changed_runtime(self):
        self.packet['output']['contracts'][self.source][g.NAMES[0]]['evm']['deployedBytecode']['object'] = 'ff'
        with self.assertRaises(ValueError):
            self.run_build()

    def test_actual_empty_vault_omitted_compiler_selectors(self):
        # Actual retained solc output has no methodIdentifiers key for this
        # zero-function contract; Foundry's artifact explicitly has {}.
        compiled = self.packet['output']['contracts'][self.source]['BridgeRecoveryVault']
        del compiled['evm']['methodIdentifiers']
        self.run_build()

    def test_omitted_selectors_reject_function_bearing_abi(self):
        compiled = self.packet['output']['contracts'][self.source]['BridgeRecoveryVault']
        del compiled['evm']['methodIdentifiers']
        entry = {'type': 'function', 'name': 'example', 'inputs': [], 'outputs': [], 'stateMutability': 'view'}
        compiled['abi'] = [entry]
        path = self.artifacts / 'BridgeRecoveryVault.json'
        artifact = g.read_json(path)
        artifact['abi'] = [entry]
        path.unlink()
        g.write_json(path, artifact)
        with self.assertRaisesRegex(ValueError, 'selectors missing'):
            self.run_build()

    def test_omitted_selectors_reject_nonempty_artifact_map(self):
        compiled = self.packet['output']['contracts'][self.source]['BridgeRecoveryVault']
        del compiled['evm']['methodIdentifiers']
        path = self.artifacts / 'BridgeRecoveryVault.json'
        artifact = g.read_json(path)
        artifact['methodIdentifiers'] = {'example()': '12345678'}
        path.unlink()
        g.write_json(path, artifact)
        with self.assertRaisesRegex(ValueError, 'selectors missing'):
            self.run_build()

    def test_present_selector_maps_still_require_exact_equality(self):
        self.packet['output']['contracts'][self.source]['BridgeRecoveryVault']['evm']['methodIdentifiers'] = {'extra()': '12345678'}
        with self.assertRaisesRegex(ValueError, 'selectors changed'):
            self.run_build()

    def test_compiler_evm_missing_or_changed(self):
        for value in (None, 'prague'):
            self.packet['input']['settings']['evmVersion'] = value
            with self.assertRaises(ValueError):
                self.run_build()

    def test_nonproduction_optimizer(self):
        self.packet['input']['settings']['optimizer']['runs'] = 1
        with self.assertRaises(ValueError):
            self.run_build()

    def test_compiler_identity_changed(self):
        self.packet['solcVersion'] = '0.8.29'
        with self.assertRaises(ValueError):
            self.run_build()

    def preprocessed_input(self, helper='37'):
        raw = (Path(__file__).parent.parent / 'test/BridgeRecoveryLedger.t.sol').read_bytes()
        # Independent fixture: its helper37 digest is pinned below to the actual
        # hosted compiler input, not generated by the guardian's reconstruction.
        compiled = raw.decode().replace(
            'new BridgeRecoveryLedger()',
            'BridgeRecoveryLedger(payable(VmContractHelper' + helper
            + '(0x7109709ECfa91a80626fF3989D68f67F5b1DD12D).deployCode({_artifact: '
            + '"contracts/vaults/BridgeRecoveryLedger.sol:BridgeRecoveryLedger"})))', 1)
        compiled += ('\n\n\ninterface VmContractHelper' + helper + ' {\n'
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
        name = 'test/BridgeRecoveryLedger.t.sol'
        (self.root / name).write_bytes(raw)
        self.packet['input']['sources'][name] = {'content': compiled}
        self.config['dynamic_test_linking'] = True
        return name, raw, compiled

    def test_actual_preprocessing_records_original_and_compiler_hashes(self):
        name, raw, compiled = self.preprocessed_input()
        self.assertEqual(g.digest(raw), 'b241b74a995271b081e874e40152970ce4ccfa8663b854e82097437f455e5911')
        actual_compiler_hash = 'c9f7af9d0b9ec53d8146c2ef8df8489e1d25b0ea3663923405fdbcd65675a13d'
        self.assertEqual(g.digest(compiled.encode()), actual_compiler_hash)
        result = self.run_build()
        self.assertEqual(result['source_sha256'][name], g.digest(raw))
        self.assertEqual(result['compiler_input_sha256'][name], actual_compiler_hash)
        self.assertEqual(result['preprocessing'], [{
            'identity': 'foundry-v1.5.1-dynamic-test-linking-ledger-setUp-v1',
            'foundry_release_commit': g.RELEASE_COMMIT, 'source': name, 'helper': 'VmContractHelper37'}])

    def test_consistent_alternate_numeric_helper(self):
        name, raw, compiled = self.preprocessed_input('2048')
        result = self.run_build()
        self.assertEqual(result['preprocessing'][0]['helper'], 'VmContractHelper2048')
        self.assertEqual(result['source_sha256'][name], g.digest(raw))
        self.assertEqual(result['compiler_input_sha256'][name], g.digest(compiled.encode()))

    def test_preprocessing_rejects_changed_raw_test_even_if_compiler_matches(self):
        name, raw, _ = self.preprocessed_input()
        (self.root / name).write_bytes(raw + b'\n// changed\n')
        self.packet['input']['sources'][name]['content'] = (raw + b'\n// changed\n').decode()
        with self.assertRaisesRegex(ValueError, 'pinned original'):
            self.run_build()

    def test_preprocessing_rejects_other_path(self):
        name, raw, compiled = self.preprocessed_input()
        del self.packet['input']['sources'][name]
        other = 'test/Other.t.sol'
        (self.root / other).write_bytes(raw)
        self.packet['input']['sources'][other] = {'content': compiled}
        with self.assertRaisesRegex(ValueError, 'outside pinned'):
            self.run_build()

    def test_preprocessing_rejects_disabled_dynamic_linking(self):
        self.preprocessed_input()
        self.config['dynamic_test_linking'] = False
        with self.assertRaisesRegex(ValueError, 'outside pinned'):
            self.run_build()

    def test_preprocessing_rejects_target_address_interface_function_or_extra_edit(self):
        name, _, compiled = self.preprocessed_input()
        mutations = (
            compiled.replace('BridgeRecoveryLedger.sol:BridgeRecoveryLedger', 'BridgeRecoveryLedger.sol:Other'),
            compiled.replace('0x7109709ECfa91a80626fF3989D68f67F5b1DD12D', '0x7109709ECfa91a80626fF3989D68f67F5b1DD12E'),
            compiled.replace('interface VmContractHelper37', 'interface VmContractHelper38'),
            compiled.replace('function deployCode(string memory _artifact)', 'function deployCode(bytes32 _artifact)'),
            compiled.replace('function getCode', 'function getOtherCode'),
            compiled.replace('function setUp() public {', 'function setUp() public virtual {'),
            compiled.replace('VmContractHelper37', 'VmContractHelper037'),
            compiled + '\n')
        for changed in mutations:
            with self.subTest(sha256=g.digest(changed.encode())):
                self.packet['input']['sources'][name]['content'] = changed
                with self.assertRaises(ValueError):
                    self.run_build()


class HistoricalReplayControls(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.fixture = Fixture()
        entry = cls.fixture.trace_entries[0]
        cls.original = copy.deepcopy(cls.fixture.files[entry['replay_file']])
        spec = importlib.util.spec_from_file_location('historical_driver_control', Path(__file__).with_name('carry-funding-gas.py'))
        cls.driver = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(cls.driver)

    def context(self):
        b = copy.deepcopy(self.original)
        return {'tx': b['transaction'], 'receipt': b['receipt'],
                'blocks': {int(block['number'], 16): block for block in b['ancestors'] + [b['target_block']]}}

    def build_both(self, context):
        tx, receipt, blocks = context['tx'], context['receipt'], context['blocks']
        n = int(tx['blockNumber'], 16)
        return (g.replay_parameters(tx, receipt, blocks),
                self.driver.historical_call_params(tx, receipt, blocks[n], blocks[n - 1],
                    [blocks[i] for i in range(max(0, n - 256), n)]))

    def test_exact_type2_and_all_supported_environment_fields(self):
        expected = self.original['exchange']['request']['params']
        canonical = [{'from': '0x' + 'a1' * 20, 'to': '0x' + f'{7:040x}',
                      'input': h(b'BridgeFundingReconciler.process')[:10] + (g.uint(1) + g.uint(0) + g.uint(32)).hex(),
                      'gas': '0xe4e1c0', 'value': '0x0', 'nonce': '0xb', 'maxFeePerGas': '0x3',
                      'maxPriorityFeePerGas': '0x1', 'type': '0x2', 'chainId': '0x7a69', 'accessList': []}, '0xb',
                     {'disableStorage': True, 'disableStack': True, 'enableMemory': False, 'enableReturnData': False,
                      'blockOverrides': {'number': '0xc', 'difficulty': '0x0', 'time': '0x3f4', 'gasLimit': '0x1c9c380',
                       'coinbase': '0x' + '00' * 20, 'random': '0x' + '00' * 32, 'baseFee': '0x1',
                       'blockHash': {str(i): h(b'genesis') if i == 0 else h(f'block{i}'.encode()) for i in range(12)}}}]
        self.assertEqual(expected, canonical)
        for actual in self.build_both(self.context()):
            self.assertEqual(actual, expected)
            self.assertEqual(set(actual[0]), {'from', 'to', 'input', 'gas', 'value', 'nonce', 'maxFeePerGas',
                                             'maxPriorityFeePerGas', 'type', 'chainId', 'accessList'})
            self.assertEqual(set(actual[2]['blockOverrides']), {'number', 'difficulty', 'time', 'gasLimit',
                                                              'coinbase', 'random', 'baseFee', 'blockHash'})
            self.assertNotIn('stateOverrides', actual[2])

    def test_empty_optional_type_fields_never_enter_dynamic_fee_call(self):
        context = self.context()
        context['tx'].update(authorizationList=[], blobVersionedHashes=[], maxFeePerBlobGas=None)
        for params in self.build_both(context):
            self.assertTrue({'authorizationList', 'blobVersionedHashes', 'maxFeePerBlobGas', 'gasPrice'}.isdisjoint(params[0]))
            self.assertEqual(params[0]['type'], '0x2')
            self.assertIn('maxFeePerGas', params[0])
            self.assertIn('maxPriorityFeePerGas', params[0])

    def test_exact_blockhash_window_at_256_and_257(self):
        for number in (256, 257):
            with self.subTest(number=number):
                context = self.context()
                template = context['blocks'][12]
                blocks = {}
                for i in range(number + 1):
                    blocks[i] = dict(template, number=hex(i), hash=h(f'boundary{i}'.encode()),
                                     parentHash=h(f'boundary{i - 1}'.encode()), timestamp=hex(1000 + i), transactions=[])
                blocks[number]['transactions'] = [context['tx']['hash']]
                context['blocks'] = blocks
                for facts in (context['tx'], context['receipt']):
                    facts.update(blockNumber=hex(number), blockHash=blocks[number]['hash'])
                context['tx']['nonce'] = hex(number - 1)
                for params in self.build_both(context):
                    hashes = params[2]['blockOverrides']['blockHash']
                    self.assertEqual(list(hashes), [str(i) for i in range(number - 256, number)])
                    self.assertEqual(hashes, {str(i): blocks[i]['hash'] for i in range(number - 256, number)})

    def test_parent_tuple_fee_access_blob_and_multi_transaction_mutations(self):
        mutations = (
            lambda c: c['blocks'][int(c['tx']['blockNumber'], 16)].update(parentHash='0x' + 'ff' * 32),
            lambda c: c['blocks'][int(c['tx']['blockNumber'], 16) - 1].update(number='0x0'),
            lambda c: c['blocks'][int(c['tx']['blockNumber'], 16)]['transactions'].append('0x' + 'ab' * 32),
            lambda c: c['tx'].update(transactionIndex='0x1'),
            lambda c: c['tx'].update(accessList=[{'address': owner(0), 'storageKeys': []}]),
            lambda c: c['tx'].update(authorizationList=[{'address': owner(0)}]),
            lambda c: c['tx'].update(blobVersionedHashes=['0x' + '11' * 32]),
            lambda c: (c['tx'].update(type='0x3'), c['receipt'].update(type='0x3')),
            lambda c: c['tx'].update(chainId='0x1'),
            lambda c: c['tx'].update(nonce='0x0'),
            lambda c: c['tx'].update(value='0x1'),
            lambda c: c['tx'].update(gas='0x1'),
            lambda c: c['tx'].update(maxPriorityFeePerGas='0xff'),
            lambda c: (c['tx'].update(gasPrice='0xff'), c['receipt'].update(effectiveGasPrice='0xff')),
            lambda c: c['receipt'].update(effectiveGasPrice='0x0'),
            lambda c: c['blocks'][int(c['tx']['blockNumber'], 16)].update(excessBlobGas='0x1'),
            lambda c: (c['blocks'][int(c['tx']['blockNumber'], 16)].update(baseFeePerGas='0x0'),
                       c['tx'].update(gasPrice='0x1'), c['receipt'].update(effectiveGasPrice='0x1')))
        for index, mutate in enumerate(mutations):
            with self.subTest(mutation=index):
                context = self.context()
                mutate(context)
                for which in (0, 1):
                    tx, receipt, blocks = context['tx'], context['receipt'], context['blocks']
                    n = int(tx['blockNumber'], 16)
                    with self.assertRaises((ValueError, KeyError)):
                        if which == 0:
                            g.replay_parameters(tx, receipt, blocks)
                        else:
                            self.driver.historical_call_params(tx, receipt, blocks[n], blocks[n - 1],
                                [blocks[i] for i in range(max(0, n - 256), n)])

    def test_guardian_rejects_every_changed_environment_or_call_field(self):
        entry = self.fixture.trace_entries[0]
        for section, keys in ((0, ('from', 'to', 'input', 'gas', 'value', 'nonce', 'maxFeePerGas', 'maxPriorityFeePerGas', 'type', 'chainId', 'accessList')),
                              (2, ('number', 'difficulty', 'time', 'gasLimit', 'coinbase', 'random', 'baseFee', 'blockHash'))):
            for key in keys:
                with self.subTest(section=section, field=key):
                    f = copy.deepcopy(self.fixture)
                    bundle = f.files[entry['replay_file']]
                    changed = bundle['exchange']['request']['params'][section]
                    changed = changed if section == 0 else changed['blockOverrides']
                    changed[key] = [] if key == 'accessList' else '0xdead'
                    if key == 'accessList':
                        changed[key] = [{'address': owner(0), 'storageKeys': []}]
                    with patch.object(g, 'read_json', side_effect=lambda path: copy.deepcopy(f.files[path.name])):
                        verifier = g.Verifier(f.root, f.art, f.rpc, f.genesis)
                        verifier.envelopes = {name: value for name, value in f.files.items() if name[:5].isdigit()}
                        verifier.blocks = {int(number, 16): block for number, block in f.blocks.items()}
                        verifier.trace_keys = {(tuple(e['case']), e['job_id'], e['cursor'], e['transaction_hash']) for e in f.trace_entries}
                        with self.assertRaisesRegex(ValueError, 'request/response mismatch'):
                            verifier.traces()

    def run_driver_trace(self, directory, trace, change_primary=False, rpc_failure=False, transport_failure=False):
        bundle, driver = copy.deepcopy(self.original), self.driver
        blocks = {b['number']: b for b in bundle['ancestors'] + [bundle['target_block']]}
        class PureRPC:
            serial = 0
            replayed = False
            def call(self, method, params):
                self.serial += 1
                if method == 'debug_traceCall':
                    if params != bundle['exchange']['request']['params']:
                        raise ValueError('request changed')
                    self.replayed = True
                    if rpc_failure:
                        error = {'code': -32000, 'message': 'deliberate unavailable replay'}
                        self.last_exchange = {'request': {'jsonrpc': '2.0', 'id': self.serial, 'method': method, 'params': params},
                                              'response': {'jsonrpc': '2.0', 'id': self.serial, 'error': error}}
                        raise driver.RpcError(error)
                    result = copy.deepcopy(trace)
                elif method == 'eth_getTransactionByHash':
                    result = bundle['transaction']
                elif method == 'eth_getTransactionReceipt':
                    result = bundle['receipt']
                elif method == 'eth_getBlockByHash':
                    result = bundle['parent_block']
                elif method == 'eth_getTransactionCount':
                    result = bundle['primary_before']['pending_nonce']
                elif method == 'eth_getBlockByNumber':
                    result = copy.deepcopy(bundle['target_block'] if params[0] == 'latest' else blocks[params[0]])
                    if params[0] == 'latest' and self.replayed and change_primary:
                        result['stateRoot'] = 'changed'
                else:
                    raise AssertionError('unexpected RPC ' + method)
                self.last_exchange = {'request': {'jsonrpc': '2.0', 'id': self.serial, 'method': method, 'params': params},
                                      'response': {'jsonrpc': '2.0', 'id': self.serial, 'result': copy.deepcopy(result)}}
                return copy.deepcopy(result)
        runner = object.__new__(driver.Runner)
        runner.out, runner.traces, runner.trace_mode, runner.rpc = Path(directory), [], 'historical-call', PureRPC()
        if transport_failure:
            backend = runner.rpc
            class BrokenTraceConnection:
                def request(self, method, path, body, headers):
                    request = json.loads(body)
                    if request['method'] == 'debug_traceCall':
                        raise OSError('deliberate transport failure before response')
                    result = backend.call(request['method'], request['params'])
                    raw = json.dumps({'jsonrpc': '2.0', 'id': request['id'], 'result': result}).encode()
                    self.response = types.SimpleNamespace(status=200, getheader=lambda _key: None, read=lambda _limit: raw)
                def getresponse(self):
                    return self.response
            runner.rpc = object.__new__(driver.RPC)
            runner.rpc.serial, runner.rpc.conn = 0, BrokenTraceConnection()
        self.last_runner = runner
        runner.trace(bundle['receipt'], (32, 0, 2), 1, 0)
        return runner

    def test_driver_historical_replay_complete_exchange_and_failed_gas_retention(self):
        trace = self.original['exchange']['response']['result']
        with tempfile.TemporaryDirectory() as directory:
            runner = self.run_driver_trace(directory, trace)
            self.assertEqual(len(runner.traces), 1)
            saved = g.read_json(Path(directory) / 'trace-32-0-2-job1-cursor0-replay.json')
            self.assertEqual(saved['exchange']['response']['result'], trace)
            self.assertEqual(saved['exchange']['request']['method'], 'debug_traceCall')
            self.assertEqual(saved['primary_before'], saved['primary_after'])
        for changed, primary in ((dict(trace, gas=trace['gas'] + 1), False), (trace, True)):
            with self.subTest(primary_changed=primary), tempfile.TemporaryDirectory() as directory:
                with self.assertRaises(ValueError):
                    self.run_driver_trace(directory, changed, primary)
                self.assertEqual(g.read_json(Path(directory) / 'trace-32-0-2-job1-cursor0.json'), changed)
                self.assertTrue((Path(directory) / 'trace-32-0-2-job1-cursor0-replay.json').exists())
                self.assertFalse((Path(directory) / 'report.json').exists())

    def test_selected_mode_never_substitutes_for_successful_trace(self):
        trace = self.original['exchange']['response']['result']
        with tempfile.TemporaryDirectory() as directory:
            with self.assertRaises(self.driver.RpcError):
                self.run_driver_trace(directory, trace, rpc_failure=True)
            self.assertEqual(self.last_runner.traces, [])
            saved = g.read_json(Path(directory) / 'trace-32-0-2-job1-cursor0-replay.json')
            self.assertIn('error', saved['exchange']['response'])
            self.assertEqual(saved['exchange']['request']['method'], 'debug_traceCall')
            self.assertIsNone(saved['primary_after'])
            self.assertFalse((Path(directory) / 'report.json').exists())
            self.assertFalse((Path(directory) / 'trace-32-0-2-job1-cursor0.json').exists())

    def test_transport_failure_retains_attempted_replay_not_previous_nonce_request(self):
        trace = self.original['exchange']['response']['result']
        with tempfile.TemporaryDirectory() as directory:
            with self.assertRaisesRegex(OSError, 'transport failure'):
                self.run_driver_trace(directory, trace, transport_failure=True)
            self.assertEqual(self.last_runner.traces, [])
            saved = g.read_json(Path(directory) / 'trace-32-0-2-job1-cursor0-replay.json')
            self.assertEqual(saved['exchange']['request']['method'], 'debug_traceCall')
            self.assertEqual(saved['exchange']['request']['params'], self.original['exchange']['request']['params'])
            self.assertIsNone(saved['exchange']['response'])
            self.assertFalse((Path(directory) / 'trace-32-0-2-job1-cursor0.json').exists())
            self.assertFalse((Path(directory) / 'report.json').exists())

    def test_guardian_rejects_post_replay_receipt_header_or_pending_nonce_mutation(self):
        entry = self.fixture.trace_entries[0]
        for fact in ('receipt', 'header', 'nonce'):
            with self.subTest(fact=fact):
                f = copy.deepcopy(self.fixture)
                original, changed = f.rpc.call, []
                def call(method, params=None):
                    result = original(method, params)
                    if changed and fact == 'nonce' and method == 'eth_getTransactionCount':
                        return hex(f.nonce + 1)
                    if method == 'debug_traceCall' and not changed:
                        changed.append(True)
                        if fact == 'receipt':
                            f.receipts[entry['transaction_hash']]['gasUsed'] = '0x1'
                        elif fact == 'header':
                            number = f.transactions[entry['transaction_hash']]['blockNumber']
                            f.blocks[number]['stateRoot'] = 'changed'
                    return result
                with patch.object(g, 'read_json', side_effect=lambda path: copy.deepcopy(f.files[path.name])), \
                        patch.object(f.rpc, 'call', side_effect=call):
                    verifier = g.Verifier(f.root, f.art, f.rpc, f.genesis)
                    verifier.envelopes = copy.deepcopy({name: value for name, value in f.files.items() if name[:5].isdigit()})
                    verifier.blocks = copy.deepcopy({int(number, 16): block for number, block in f.blocks.items()})
                    verifier.trace_keys = {(tuple(e['case']), e['job_id'], e['cursor'], e['transaction_hash']) for e in f.trace_entries}
                    with self.assertRaisesRegex(ValueError, 'changed primary history'):
                        verifier.traces()

    def test_default_cli_mode_and_audited_source_pins(self):
        tree = ast.parse(Path(__file__).with_name('carry-funding-gas.py').read_text())
        option = next(n for n in ast.walk(tree) if isinstance(n, ast.Call) and isinstance(n.func, ast.Attribute)
                      and n.func.attr == 'add_argument' and n.args and isinstance(n.args[0], ast.Constant)
                      and n.args[0].value == '--trace-mode')
        self.assertEqual(next(k.value.value for k in option.keywords if k.arg == 'default'), 'transaction')
        for source, expected in g.REPLAY_SOURCE_PINS.items():
            self.assertEqual(g.digest((Path(__file__).parent.parent / source).read_bytes()), expected)

    def test_replay_cannot_mutate_primary_owner_prefix_or_sealed_progress(self):
        for fact in ('prefix', 'job'):
            with self.subTest(fact=fact):
                f = copy.deepcopy(self.fixture)
                original = f.rpc.call
                changed = []
                def call(method, params=None):
                    result = original(method, params)
                    if method == 'debug_traceCall' and not changed:
                        changed.append(True)
                        case = f.cases[-1]
                        if fact == 'prefix':
                            f.views[(case['ledger'], 'BridgeRecoveryLedger', 'historicalOwnerAt', (64,), 'latest')] = [owner(999)]
                        else:
                            key = (case['reconciler'], 'BridgeFundingReconciler', 'jobProgress', (1,), 'latest')
                            f.views[key][0]['isSealed'] = False
                    return result
                with patch.object(f.rpc, 'call', side_effect=call):
                    with self.assertRaisesRegex(ValueError, 'post-replay'):
                        f.run()


class ResourceControls(unittest.TestCase):
    def metrics(self, physical=None, current=None, limit=None):
        files = {'/proc/meminfo': '' if physical is None else f'MemAvailable: {physical // 1024} kB\n',
                 '/proc/self/cgroup': '0::/experiment\n',
                 '/sys/fs/cgroup/experiment/memory.current': '' if current is None else str(current),
                 '/sys/fs/cgroup/experiment/memory.max': '' if limit is None else str(limit),
                 '/sys/fs/cgroup/experiment/memory.events': 'low 0\nhigh 2\nmax 0\noom 0\noom_kill 0\n'}
        return g.memory_metrics(read=lambda path: files.get(path, ''))

    def test_physical_and_finite_cgroup_minimum_and_threshold(self):
        reserve = g.RESOURCE_RESERVE
        metrics = self.metrics(8 * reserve, 3 * reserve, 5 * reserve)
        self.assertEqual(metrics['headroom_bytes'], 2 * reserve)
        self.assertEqual(metrics['cgroup_events']['high'], 2)
        g.resource_reserve(metrics)
        g.resource_reserve(self.metrics(reserve, 0, 2 * reserve))
        for low in (self.metrics(reserve - 1024, 0, 8 * reserve),
                    self.metrics(8 * reserve, reserve + 1, 2 * reserve)):
            with self.assertRaisesRegex(ValueError, 'below 1 GiB'):
                g.resource_reserve(low)

    def test_single_usable_metric_unlimited_and_missing_metrics(self):
        reserve = g.RESOURCE_RESERVE
        g.resource_reserve(self.metrics(None, reserve, 3 * reserve))
        physical_only = self.metrics(3 * reserve, reserve, 'max')
        self.assertEqual(physical_only['cgroup_max_bytes'], 'unlimited')
        self.assertIsNone(physical_only['cgroup_headroom_bytes'])
        g.resource_reserve(physical_only)
        for missing in (self.metrics(), self.metrics(None, reserve, 'max'),
                        g.memory_metrics(read=lambda _path: 'malformed')):
            self.assertIsNone(missing['headroom_bytes'])
            with self.assertRaisesRegex(ValueError, 'unavailable'):
                g.resource_reserve(missing)

    def test_diagnostic_reads_and_owned_process_samples_fail_explicitly(self):
        with patch.object(Path, 'open', side_effect=OSError('unreadable')):
            self.assertEqual(g.diagnostic_text('/proc/meminfo'), '')
        child = types.SimpleNamespace(reaped=False, pid=123, owned=lambda: None)
        with patch.object(g, 'diagnostic_text', return_value='VmRSS: 64 kB\nVmHWM: 96 kB\n') as read:
            self.assertEqual(g.process_memory(child), {'rss_kib': 64, 'hwm_kib': 96})
            read.assert_called_once_with('/proc/123/status')
        child.reaped = True
        with patch.object(g, 'diagnostic_text', side_effect=AssertionError('read reaped child')):
            self.assertEqual(g.process_memory(child), 'unavailable')
        child.reaped = False
        def lost():
            raise ValueError('ownership unavailable')
        child.owned = lost
        self.assertEqual(g.process_memory(child), 'unavailable')

    def test_diagnostic_output_is_flushed_bounded_and_cannot_block_cleanup(self):
        with patch('builtins.print') as output:
            g.diagnostic({'event': 'resources', 'phase': 'x' * 3000})
            self.assertIs(output.call_args.kwargs['flush'], True)
            self.assertLessEqual(len(output.call_args.args[0]), 2060)
        with patch('builtins.print', side_effect=BrokenPipeError('stdout closed')):
            g.diagnostic({'event': 'cleanup-start'})


class BoundaryControls(unittest.TestCase):
    def setUp(self):
        self.stdout = io.StringIO()
        output = patch.object(g.sys, 'stdout', self.stdout)
        output.start()
        self.addCleanup(output.stop)
        metrics = patch.object(g, 'memory_metrics', return_value={'headroom_bytes': 8 * g.RESOURCE_RESERVE})
        metrics.start()
        self.addCleanup(metrics.stop)

    def test_resource_abort_retains_owned_cleanup_and_progress_is_not_acceptance(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            output = root / 'output'
            output.write_text('')
            state, children = {'now': 0, 'pressure': False}, []
            def metrics():
                return {'headroom_bytes': 0 if state['pressure'] else 8 * g.RESOURCE_RESERVE}
            def child(registry, argv, *args):
                record = types.SimpleNamespace(argv=argv, reaped=False)
                registry.append(record)
                children.append(record)
                def finish(monitor):
                    for instant in (0, 1, 4.9, 5):
                        state['now'] = instant
                        monitor()
                    state.update(now=5.1, pressure=True)
                    monitor()
                record.finish = finish
                def close():
                    record.reaped = True
                    return 0
                record.close = close
                return record
            with patch.object(g, 'hosted_guard', return_value=root), patch.object(g, 'PINS', {}), \
                    patch.dict(os.environ, {'GITHUB_OUTPUT': str(output)}), \
                    patch.object(g, 'memory_metrics', side_effect=metrics), \
                    patch.object(g.time, 'monotonic', side_effect=lambda: state['now']), \
                    patch.object(g, 'action_tool', return_value={'path': '/official/tool', 'sha256': 'synthetic'}), \
                    patch.object(g, 'OwnedChild', side_effect=child):
                with self.assertRaisesRegex(ValueError, 'reserve below 1 GiB'):
                    g.native_run()
            self.assertEqual(len(children), 1)
            self.assertTrue(children[0].reaped)
            cleanup = g.read_json(root / '.carry-funding-gas-ci/cleanup.json')
            self.assertEqual(len(cleanup), 1)
            self.assertTrue(cleanup[0]['cleaned'])
            self.assertTrue((root / '.carry-funding-gas-ci/failure.json').exists())
            self.assertFalse((root / '.carry-funding-gas-ci/accepted.json').exists())
            events = [json.loads(line.removeprefix('CARRY_GAS ')) for line in self.stdout.getvalue().splitlines()]
            self.assertEqual([e['elapsed_s'] for e in events if e['event'] == 'resources'], [0, 5, 5.1])
            self.assertIn('command-start', [e['event'] for e in events])
            self.assertIn('cleanup-complete', [e['event'] for e in events])
            self.assertNotIn('acceptance-written', [e['event'] for e in events])

    def test_cleanup_marker_allocation_or_ordinary_failure_never_skips_owned_cleanup(self):
        clock = g.time.monotonic
        for diagnostic_error in (MemoryError('telemetry allocation failed'), RuntimeError('telemetry failed')):
            with self.subTest(error=type(diagnostic_error).__name__), tempfile.TemporaryDirectory() as directory:
                root = Path(directory)
                output = root / 'output'
                output.write_text('')
                state, closes = {'fail_next_clock': False}, []
                def now():
                    if state.pop('fail_next_clock', False):
                        raise diagnostic_error
                    return clock()
                def child(registry, argv, *args):
                    record = types.SimpleNamespace(argv=argv, reaped=False)
                    registry.append(record)
                    def finish(_monitor):
                        state['fail_next_clock'] = True  # Next allocation is cleanup-start telemetry.
                        raise ValueError('original experiment failure')
                    record.finish = finish
                    def close():
                        closes.append(record)
                        record.reaped = True
                        return 0
                    record.close = close
                    return record
                with patch.object(g, 'hosted_guard', return_value=root), patch.object(g, 'PINS', {}), \
                        patch.dict(os.environ, {'GITHUB_OUTPUT': str(output)}), \
                        patch.object(g.time, 'monotonic', side_effect=now), \
                        patch.object(g, 'action_tool', return_value={'path': '/official/tool', 'sha256': 'synthetic'}), \
                        patch.object(g, 'OwnedChild', side_effect=child):
                    with self.assertRaisesRegex(ValueError, 'original experiment failure'):
                        g.native_run()
                self.assertEqual(len(closes), 1)
                self.assertTrue(closes[0].reaped)
                cleanup = g.read_json(root / '.carry-funding-gas-ci/cleanup.json')
                self.assertEqual(len(cleanup), 1)
                self.assertTrue(cleanup[0]['cleaned'])
                failure = g.read_json(root / '.carry-funding-gas-ci/failure.json')
                self.assertEqual(failure['status'], 'incomplete')
                self.assertEqual(failure['error'], 'ValueError: original experiment failure')
                self.assertFalse((root / '.carry-funding-gas-ci/accepted.json').exists())

    def test_missing_headroom_aborts_before_heavy_work_with_explicit_unknown(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            output = root / 'output'
            output.write_text('')
            with patch.object(g, 'hosted_guard', return_value=root), patch.object(g, 'PINS', {}), \
                    patch.dict(os.environ, {'GITHUB_OUTPUT': str(output)}), \
                    patch.object(g, 'memory_metrics', return_value={'headroom_bytes': None}), \
                    patch.object(g.subprocess, 'Popen', side_effect=AssertionError('spawned heavy work')):
                with self.assertRaisesRegex(ValueError, 'headroom unavailable'):
                    g.native_run()
            self.assertIn('"headroom_bytes":"unavailable"', self.stdout.getvalue())
            self.assertTrue((root / '.carry-funding-gas-ci/failure.json').exists())
            self.assertFalse((root / '.carry-funding-gas-ci/accepted.json').exists())

    def test_owned_node_uses_selective_historical_driver_mode(self):
        source = Path(__file__).with_name('carry-funding-gas-ci.py').read_text()
        def check(text):
            assignments = [node for node in ast.walk(ast.parse(text)) if isinstance(node, ast.Assign)
                           and any(isinstance(target, ast.Name) and target.id == 'node' for target in node.targets)
                           and isinstance(node.value, ast.Call) and isinstance(node.value.func, ast.Name)
                           and node.value.func.id == 'OwnedChild']
            self.assertEqual(len(assignments), 1)
            argv = assignments[0].value.args[1]
            self.assertIsInstance(argv, ast.List)
            literals = [item.value for item in argv.elts if isinstance(item, ast.Constant)]
            self.assertNotIn('--steps-tracing', literals)
            self.assertEqual(literals[literals.index('--hardfork') + 1], 'prague')
            driver = next(node for node in ast.walk(ast.parse(text)) if isinstance(node, ast.Assign)
                          and any(isinstance(target, ast.Name) and target.id == 'driver' for target in node.targets)
                          and isinstance(node.value, ast.Call))
            arguments = [item.value for item in driver.value.args[1].elts if isinstance(item, ast.Constant)]
            self.assertEqual(arguments[arguments.index('--trace-mode') + 1], 'historical-call')
        check(source)
        with self.assertRaises(AssertionError):
            check(source.replace("'--trace-mode', 'historical-call'", "'--trace-mode', 'transaction'", 1))

    def test_failed_driver_trace_is_retained_before_rejection(self):
        driver_spec = importlib.util.spec_from_file_location('driver_trace_control', Path(__file__).with_name('carry-funding-gas.py'))
        driver = importlib.util.module_from_spec(driver_spec)
        driver_spec.loader.exec_module(driver)
        receipt = {'transactionHash': '0x' + '12' * 32}
        for trace, error in (({'failed': False, 'structLogs': [{'op': 'SLOAD', 'gasCost': 100}]}, 'cold first-touch'),
                             ({'failed': True, 'structLogs': [], 'returnValue': '0x'}, 'opcode trace unavailable')):
            with self.subTest(trace=trace), tempfile.TemporaryDirectory() as directory:
                runner = object.__new__(driver.Runner)
                runner.out, runner.traces = Path(directory), []
                calls = []
                def rpc(method, params):
                    calls.append((method, params))
                    return copy.deepcopy(trace)
                runner.rpc = types.SimpleNamespace(call=rpc)
                with self.assertRaisesRegex(ValueError, error):
                    runner.trace(receipt, (32, 0, 2), 1, 0)
                self.assertEqual(g.read_json(runner.out / 'trace-32-0-2-job1-cursor0.json'), trace)
                self.assertEqual(calls, [('debug_traceTransaction', [receipt['transactionHash'], {
                    'disableStorage': True, 'disableStack': True, 'enableMemory': False, 'enableReturnData': False}])])
                self.assertEqual(runner.traces, [])
                self.assertFalse((runner.out / 'report.json').exists())

    def test_upload_ownership_collision_never_emits_flag(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            output = root / 'output'
            output.write_text('')
            evidence = root / '.carry-funding-gas-ci'
            evidence.mkdir()
            sentinel = evidence / 'preexisting-secret'
            sentinel.write_text('private')
            with patch.dict(os.environ, {'GITHUB_OUTPUT': str(output)}):
                with self.assertRaises(FileExistsError):
                    g.claim_evidence(root)
            self.assertEqual(output.read_text(), '')
            self.assertEqual(sentinel.read_text(), 'private')

    def test_owned_failure_emits_flag_and_retains_failure_only(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            output = root / 'output'
            output.write_text('')
            with patch.object(g, 'hosted_guard', return_value=root), patch.object(g, 'PINS', {}), \
                    patch.dict(os.environ, {'GITHUB_OUTPUT': str(output)}), \
                    patch.object(g, 'action_tool', side_effect=ValueError('injected owned failure')), \
                    patch.object(g.subprocess, 'Popen', side_effect=AssertionError('native work')):
                with self.assertRaisesRegex(ValueError, 'injected owned failure'):
                    g.native_run()
            self.assertEqual(output.read_text(), 'evidence_owned=true\n')
            self.assertTrue((root / '.carry-funding-gas-ci/failure.json').is_file())
            self.assertFalse((root / '.carry-funding-gas-ci/accepted.json').exists())

    def test_post_reap_close_failure_is_retained_without_retrying(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            output = root / 'output'
            output.write_text('')
            closes = []
            def child(registry, argv, *args):
                record = types.SimpleNamespace(argv=argv, reaped=False)
                registry.append(record)
                record.finish = lambda monitor: monitor()
                def close():
                    closes.append(record)
                    record.reaped = True
                    raise ValueError('injected stream failure after reap')
                record.close = close
                return record
            with patch.object(g, 'hosted_guard', return_value=root), patch.object(g, 'PINS', {}), \
                    patch.dict(os.environ, {'GITHUB_OUTPUT': str(output)}), \
                    patch.object(g, 'action_tool', return_value={'path': '/official/tool', 'sha256': 'synthetic'}), \
                    patch.object(g, 'OwnedChild', side_effect=child):
                with self.assertRaisesRegex(ValueError, 'injected stream failure after reap'):
                    g.native_run()
            cleanup = g.read_json(root / '.carry-funding-gas-ci/cleanup.json')
            self.assertEqual(len(closes), 1)
            self.assertEqual(len(cleanup), 1)
            self.assertEqual(cleanup[0]['command'], 'git')
            self.assertIs(cleanup[0]['cleaned'], False)
            self.assertIn('after reap', cleanup[0]['error'])
            self.assertFalse((root / '.carry-funding-gas-ci/accepted.json').exists())

    def test_workflow_upload_requires_exact_guardian_ownership(self):
        workflow = Path(__file__).parent.parent / '.github/workflows/carry-funding-gas.yml'
        text = workflow.read_text()
        self.assertIn('id: guardian', text)
        self.assertIn('foundry-rs/foundry-toolchain@' + g.ACTION_COMMIT, text)
        self.assertIn("if: ${{ always() && steps.guardian.outputs.evidence_owned == 'true' }}", text)

    def test_official_action_root_elf_and_identity_drift(self):
        with tempfile.TemporaryDirectory() as directory:
            home = Path(directory)
            path = home / '.foundry/bin/forge'
            path.parent.mkdir(parents=True)
            elf = b'\x7fELF\x02\x01' + bytes(12) + (62).to_bytes(2, 'little')
            path.write_bytes(elf)
            path.chmod(0o700)
            first = g.action_tool('forge', home)
            self.assertEqual(first['path'], str(path.resolve()))
            with patch.object(g, 'action_tool', side_effect=lambda name: g.tool_identity(path.resolve())):
                g.unchanged_tools({'forge': first})
                path.write_bytes(elf + b'changed')
                with self.assertRaisesRegex(ValueError, 'identity changed'):
                    g.unchanged_tools({'forge': first})
            path.write_text('#!/bin/sh\necho 1.5.1\n')
            with self.assertRaisesRegex(ValueError, 'ELF'):
                g.action_tool('forge', home)
            path.unlink()
            outside = home / 'outside'
            outside.write_bytes(elf)
            outside.chmod(0o700)
            path.symlink_to(outside)
            with self.assertRaisesRegex(ValueError, 'escaped'):
                g.action_tool('forge', home)

    def test_release_identity_requires_exact_version_commit_and_profile(self):
        # Exact raw version logs retained from actual hosted run 41470997573.
        # The forge/anvil records differ only in the tool name.
        for name in ('forge', 'anvil'):
            version = (name + ' Version: 1.5.1-v1.5.1\n'
                       'Commit SHA: b0a9dd9ceda36f63e2326ce530c10e6916f4b8a2\n'
                       'Build Timestamp: 2025-12-19T14:07:55.455914129Z (1766153275)\n'
                       'Build Profile: maxperf\n')
            g.release_identity(name, version)
            for bad in (version.replace('1.5.1-v1.5.1', '11.5.1-fake'),
                        version.replace('1.5.1-v1.5.1', '1.5.1-stable'),
                        version.replace(g.RELEASE_COMMIT, '0' * 40), version.replace('maxperf', 'dist')):
                with self.assertRaises(ValueError):
                    g.release_identity(name, bad)

    def test_native_guard_precedes_every_native_or_write_boundary(self):
        with patch.dict(os.environ, {}, clear=True), \
                patch.object(g.subprocess, 'Popen', side_effect=AssertionError('spawned')), \
                patch.object(Path, 'mkdir', side_effect=AssertionError('wrote')), \
                patch.object(g.OwnedChild, 'close', side_effect=AssertionError('cleaned')):
            with self.assertRaisesRegex(ValueError, 'GitHub-hosted'):
                g.native_run()

    def test_registered_before_spawn_and_partial_identity_failure_never_signals(self):
        registry = []
        fake = types.SimpleNamespace(pid=10101, stdout=types.SimpleNamespace(close=lambda: None))
        def spawn(*args, **kwargs):
            self.assertEqual(len(registry), 1)
            self.assertIsNone(registry[0].proc)
            self.assertTrue(kwargs['start_new_session'])
            self.assertNotIn('preexec_fn', kwargs)
            return fake
        with patch.object(g.subprocess, 'Popen', side_effect=spawn), \
                patch.object(g.OwnedChild, 'identity', side_effect=OSError('identity unavailable')), \
                patch.object(g.os, 'killpg') as kill:
            with self.assertRaises(OSError):
                g.OwnedChild(registry, ['synthetic'], Path('unused'), Path('.'), 1)
            self.assertEqual(registry[0].pid, fake.pid)
            with self.assertRaisesRegex(ValueError, 'not established'):
                registry[0].close()
            kill.assert_not_called()

    def test_registered_thread_setup_failure_keeps_verified_anchor(self):
        registry = []
        fake = types.SimpleNamespace(pid=10101, stdout=types.SimpleNamespace(close=lambda: None))
        identity = (os.getpid(), fake.pid, '123')
        with patch.object(g.subprocess, 'Popen', return_value=fake), \
                patch.object(g.OwnedChild, 'identity', return_value=identity), \
                patch.object(g.threading.Thread, 'start', side_effect=RuntimeError('thread unavailable')):
            with self.assertRaises(RuntimeError):
                g.OwnedChild(registry, ['synthetic'], Path('unused'), Path('.'), 1)
            self.assertEqual(len(registry), 1)
            registry[0].owned()

    def test_cancellation_during_construction_is_deferred_to_checkpoint(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            output = root / 'output'
            output.write_text('')
            handlers, children = {}, []
            def handler(sig, callback):
                handlers[sig] = callback
                return signal.SIG_DFL
            def child(registry, argv, *args):
                record = types.SimpleNamespace(argv=argv, reaped=False)
                registry.append(record)
                children.append(record)
                # Simulate delivery after native spawn but before constructor
                # return. The installed handler must not raise here.
                handlers[signal.SIGTERM](signal.SIGTERM, None)
                record.finish = lambda monitor: monitor()
                def close():
                    record.reaped = True
                    return 0
                record.close = close
                return record
            with patch.object(g, 'hosted_guard', return_value=root), patch.object(g, 'PINS', {}), \
                    patch.dict(os.environ, {'GITHUB_OUTPUT': str(output)}), \
                    patch.object(g, 'action_tool', return_value={'path': '/official/tool', 'sha256': 'synthetic'}), \
                    patch.object(g.signal, 'signal', side_effect=handler), patch.object(g, 'OwnedChild', side_effect=child):
                with self.assertRaisesRegex(ValueError, 'interrupted'):
                    g.native_run()
            self.assertTrue(children and all(c.reaped for c in children))
            self.assertTrue((root / '.carry-funding-gas-ci/failure.json').is_file())
            self.assertFalse((root / '.carry-funding-gas-ci/accepted.json').exists())

    def test_exact_hosted_environment_and_workspace(self):
        env = {'CI': 'true', 'GITHUB_ACTIONS': 'true', 'RUNNER_ENVIRONMENT': 'github-hosted',
               'GITHUB_WORKSPACE': '/home/runner/work/repo/repo'}
        with patch.object(g.sys, 'platform', 'linux'), patch.object(Path, 'resolve', lambda self: self):
            self.assertEqual(str(g.hosted_guard(env, env['GITHUB_WORKSPACE'])), env['GITHUB_WORKSPACE'])
            for key in env:
                bad = dict(env, **{key: 'wrong'})
                with self.assertRaises(ValueError):
                    g.hosted_guard(bad, '/home/runner/work/repo/repo')
            with self.assertRaises(ValueError):
                g.hosted_guard(env, '/Users/person/repo')

    def child(self):
        child = object.__new__(g.OwnedChild)
        child.argv = ['synthetic']
        child.pid = 10101
        child.start = (os.getpid(), child.pid, '123')
        child.reaped = False
        child.error = None
        child.started = 100
        child.timeout = 5
        child.proc = types.SimpleNamespace(returncode=None)
        child.thread = types.SimpleNamespace(ident=1, join=lambda **kw: None, is_alive=lambda: False)
        return child

    def test_child_timeout_and_nonzero_are_rejected_without_native_work(self):
        child = self.child()
        with patch.object(g.time, 'monotonic', return_value=106):
            with self.assertRaisesRegex(ValueError, 'deadline'):
                child.health()
        child.started = g.time.monotonic()
        with patch.object(child, 'observed', return_value=types.SimpleNamespace(si_code=os.CLD_EXITED, si_status=7)):
            with self.assertRaisesRegex(ValueError, 'child failed'):
                child.finish()

    def test_waitid_retains_child_with_wnowait(self):
        child = self.child()
        with patch.object(child, 'identity', return_value=child.start), patch.object(g.os, 'waitid', return_value=None) as call:
            child.observed()
            self.assertTrue(call.call_args.args[2] & os.WNOWAIT)

    def test_signals_precede_reap_and_none_follow_it(self):
        child = self.child()
        events = []
        with patch.object(child, 'identity', return_value=child.start), \
                patch.object(g.os, 'killpg', side_effect=lambda pid, sig: events.append(('signal', sig))), \
                patch.object(child, 'observed', return_value=object()), \
                patch.object(child, 'group_alive', return_value=False), \
                patch.object(g.os, 'waitpid', side_effect=lambda *args: (events.append(('reap', None)) or (child.pid, 0))):
            self.assertEqual(child.close(), 0)
            self.assertEqual(events, [('signal', signal.SIGTERM), ('signal', signal.SIGKILL), ('reap', None)])
            with self.assertRaisesRegex(ValueError, 'already reaped'):
                child.signal_group(signal.SIGKILL)
            self.assertEqual(len(events), 3)

    def test_pid_reuse_or_ownership_loss_never_signals(self):
        child = self.child()
        for identity in ((os.getpid(), child.pid, '456'), (1, child.pid, '123'), (os.getpid(), 2, '123')):
            with patch.object(child, 'identity', return_value=identity), patch.object(g.os, 'killpg') as kill:
                with self.assertRaisesRegex(ValueError, 'ownership'):
                    child.close()
                kill.assert_not_called()
        with patch.object(child, 'identity', side_effect=OSError()), patch.object(g.os, 'killpg') as kill:
            with self.assertRaisesRegex(ValueError, 'ownership lost'):
                child.close()
            kill.assert_not_called()

    def test_cleanup_failure_is_rejected(self):
        child = self.child()
        child.error = 'stream failed'
        with patch.object(child, 'signal_group'), patch.object(child, 'observed', return_value=object()), \
                patch.object(child, 'group_alive', return_value=False), patch.object(g.os, 'waitpid', return_value=(child.pid, 0)):
            with self.assertRaisesRegex(ValueError, 'stream cleanup failed'):
                child.close()

    def test_rpc_rejects_nonloopback_without_connecting(self):
        for url in ('https://127.0.0.1:8545', 'http://example.com:8545', 'http://localhost:8545', 'http://127.0.0.1:8545/?secret=x'):
            with self.assertRaises(ValueError):
                g.RPC(url)

    def test_duplicate_json_keys_rejected(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / 'duplicate.json'
            path.write_text('{"status":"failed","status":"passed"}')
            with self.assertRaisesRegex(ValueError, 'duplicate JSON'):
                g.read_json(path)

    def test_tuple_array_selector_canonicalization(self):
        self.assertEqual(g.abi_type({'type': 'tuple[]', 'components': [{'type': 'uint256'}, {'type': 'address'}]}), '(uint256,address)[]')

    def test_strict_abi_controls(self):
        for fields, raw in (([{'type': 'bool'}], g.uint(2)), ([{'type': 'address'}], g.uint(2**160)),
                            ([{'type': 'uint8'}], g.uint(256)), ([{'type': 'uint256'}], b'\x00'),
                            ([{'type': 'uint256'}], g.uint(1) * 2)):
            with self.assertRaises(ValueError):
                g.decode_words(fields, raw)


if __name__ == '__main__':
    unittest.main(verbosity=2)
