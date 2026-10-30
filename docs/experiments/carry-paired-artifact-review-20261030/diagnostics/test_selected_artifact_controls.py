#!/usr/bin/env python3
"""Synthetic instrument controls; not production/Foundry tests or protocol evidence."""
import copy
import hashlib
import json
import io
import contextlib
from unittest import mock
from pathlib import Path
import tempfile
import unittest
import selected_artifact_diagnostics as d


class DiagnosticControls(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        keccak, cls.provider = d.crypto_provider()
        cls.keccak = staticmethod(keccak)

    def fn(self, name='transfer', inputs=None, outputs=None):
        return {'type':'function', 'name':name,
                'inputs': inputs if inputs is not None else [{'name':'to','type':'address'}, {'name':'amount','type':'uint256'}],
                'outputs': outputs if outputs is not None else [{'name':'','type':'bool'}], 'stateMutability':'nonpayable'}

    def artifact(self, abi):
        return {'abi':copy.deepcopy(abi), 'methodIdentifiers':d.selector_map(abi, self.keccak)}

    def metadata(self, abi):
        return {'output':{'abi':copy.deepcopy(abi)}}

    def cbor(self, payload=None):
        if payload is None:
            payload = b'\xa2\x64ipfs\x58\x22\x12\x20' + bytes(32) + b'\x64solc\x43\x00\x08\x1c'
        return b'\x60\x00\x00' + payload + len(payload).to_bytes(2,'big')

    def test_known_keccak_not_sha3(self):
        self.assertEqual(self.keccak(b'transfer(address,uint256)').hex()[:8], 'a9059cbb')
        self.assertNotEqual(self.keccak(b''), hashlib.sha3_256(b'').digest())

    def test_known_abi_spec_selector(self):
        f = self.fn('baz', [{'type':'uint32'},{'type':'bool'}], [])
        self.assertEqual(d.selector_map([f], self.keccak), {'baz(uint32,bool)':'cdcd77c0'})

    def test_nested_tuple_arrays_signature_and_overload(self):
        t = {'type':'tuple[2][]', 'components':[{'type':'uint'}, {'type':'tuple[]','components':[{'type':'address'},{'type':'bytes32[3]'}]}]}
        self.assertEqual(d.canonical_type(t), '(uint256,(address,bytes32[3])[])[2][]')
        f = self.fn('f', [t], [])
        g = self.fn('f', [{'type':'uint256[]'}], [])
        result = d.selector_map([f,g], self.keccak)
        self.assertEqual(set(result), {'f((uint256,(address,bytes32[3])[])[2][])', 'f(uint256[])'})
        self.assertEqual(len(set(result.values())),2)

    def test_complete_entry_order_is_not_abi_drift(self):
        abi = [self.fn(), {'type':'event','name':'Moved','inputs':[{'name':'x','type':'uint256','indexed':True}], 'anonymous':False}]
        c = d.coherence(self.artifact(abi), self.metadata(list(reversed(abi))), self.keccak)
        self.assertFalse(c['ordered_abi_list_equal'])
        self.assertTrue(c['exact_full_entry_multiset_equal'])

    def test_output_change_invisible_to_selectors_is_detected(self):
        abi = [self.fn()]
        changed = copy.deepcopy(abi)
        changed[0]['outputs'] = [{'type':'uint256','name':''}]
        c = d.coherence(self.artifact(changed), self.metadata(abi), self.keccak)
        self.assertTrue(c['derived_selectors_equal_method_identifiers'])
        self.assertFalse(c['exact_full_entry_multiset_equal'])

    def test_event_indexing_change_invisible_to_selectors_is_detected(self):
        abi = [self.fn(), {'type':'event','name':'Moved','inputs':[{'name':'x','type':'uint256','indexed':True}], 'anonymous':False}]
        changed = copy.deepcopy(abi)
        changed[1]['inputs'][0]['indexed'] = False
        self.assertFalse(d.coherence(self.artifact(changed), self.metadata(abi), self.keccak)['exact_full_entry_multiset_equal'])

    def test_mutability_change_invisible_to_selectors_is_detected(self):
        abi = [self.fn()]
        changed = copy.deepcopy(abi)
        changed[0]['stateMutability'] = 'payable'
        self.assertFalse(d.coherence(self.artifact(changed), self.metadata(abi), self.keccak)['exact_full_entry_multiset_equal'])

    def test_duplicate_entry_multiplicity_is_preserved(self):
        event = {'type':'event','name':'Moved','inputs':[], 'anonymous':False}
        self.assertFalse(d.coherence(self.artifact([event,event]), self.metadata([event]), self.keccak)['exact_full_entry_multiset_equal'])

    def test_symmetric_wrong_selectors_are_detected(self):
        # Both pair sides can share this corruption and still compare equal.
        a = self.artifact([self.fn()])
        a['methodIdentifiers']['transfer(address,uint256)'] = '00000000'
        b = copy.deepcopy(a)
        self.assertEqual(a,b)
        c = d.coherence(a,self.metadata(a['abi']),self.keccak)
        self.assertFalse(c['derived_selectors_equal_method_identifiers'])
        self.assertEqual(c['wrong_selectors'],['transfer(address,uint256)'])

    def test_missing_extra_signatures(self):
        a = self.artifact([self.fn()])
        a['methodIdentifiers'] = {'unknown()':'00000000'}
        c = d.coherence(a,self.metadata(a['abi']),self.keccak)
        self.assertEqual(c['missing_signatures'],['transfer(address,uint256)'])
        self.assertEqual(c['extra_signatures'],['unknown()'])

    def test_malformed_abi_refuses(self):
        bad = [{'type':'tuple'}, {'type':'uint7'}, {'type':'bytes33'}, {'type':'nonsense'}, {'type':'address[0]'}, {'type':'tuple[]','components':'bad'}]
        for x in bad:
            with self.subTest(x=x), self.assertRaises(d.Inconclusive):
                d.canonical_type(x)
        with self.assertRaises(d.Inconclusive):
            d.selector_map([self.fn(),self.fn()],self.keccak)

    def test_source_binding_detects_changed_bytes_and_wrong_digest(self):
        original = b'pragma solidity ^0.8.28; contract L {}\n'
        candidate = original+b'// changed\n'
        metadata = {'sources':{d.LEDGER_SOURCE:{'keccak256':'0x'+self.keccak(original).hex()}}}
        self.assertTrue(d.source_binding(original,metadata,self.keccak)['matches'])
        self.assertFalse(d.source_binding(candidate,metadata,self.keccak)['matches'])
        metadata['sources'][d.LEDGER_SOURCE]['keccak256'] = '0x'+'0'*64
        self.assertFalse(d.source_binding(original,metadata,self.keccak)['matches'])
        metadata['sources'][d.LEDGER_SOURCE]['keccak256'] = 'not-a-keccak'
        with self.assertRaises(d.Inconclusive):
            d.source_binding(original,metadata,self.keccak)

    def test_zero_padded_elementary_widths_and_array_lengths_refuse(self):
        for value in ('uint0256', 'int008', 'bytes01', 'ufixed0128x018', 'fixed128x018',
                      'uint256[01]', 'uint256[0]', 'tuple[02][]'):
            with self.subTest(value=value), self.assertRaises(d.Inconclusive):
                d.canonical_type({'type':value, **({'components':[]} if value.startswith('tuple') else {})})
        for value in ('uint256', 'int8', 'bytes1', 'ufixed128x18', 'uint256[1][]'):
            with self.subTest(value=value):
                self.assertEqual(d.canonical_type({'type':value}), value)

    def test_manifest_pin_mismatch_refuses_before_json_parse(self):
        with tempfile.TemporaryDirectory() as dirname:
            p = Path(dirname)/'manifest.json'
            p.write_bytes(b'invalid JSON must not be parsed')
            with mock.patch.object(d, 'json_bytes', side_effect=AssertionError('parse must not run')):
                with self.assertRaisesRegex(d.Inconclusive, 'expected manifest SHA256 mismatch'):
                    d.analyze(p, '0'*64)

    def test_cli_requires_manifest_sha256(self):
        with tempfile.TemporaryDirectory() as dirname:
            output = Path(dirname)/'receipt.json'
            with mock.patch.object(d.sys, 'argv', ['diagnostic', '--manifest', 'unused', '--output', str(output)]):
                with contextlib.redirect_stderr(io.StringIO()) as error:
                    with self.assertRaises(SystemExit) as stopped:
                        d.main()
            self.assertEqual(stopped.exception.code, 2)
            self.assertIn('--manifest-sha256',error.getvalue())
            self.assertFalse(output.exists())

    def test_json_duplicate_nonfinite_refuse(self):
        for raw in (b'{"a":1,"a":2}', b'{"a":NaN}'):
            with self.assertRaises(d.Inconclusive):
                d.json_bytes(raw)

    def test_nonhex_unresolved_odd_bytecode_refuse(self):
        for raw in ('0x0','0x__link__','0x00 00'):
            with self.assertRaises(d.Inconclusive):
                d.decode_code({'bytecode':{'object':raw}},'bytecode')

    def test_valid_cbor_offsets_and_schema(self):
        code = self.cbor()
        info,prefix,aux = d.trailer(code)
        self.assertEqual(prefix,b'\x60\x00\x00')
        self.assertEqual(info['start'],3)
        self.assertEqual(info['trailer_bytes'],53)
        self.assertEqual(info['keys'],['ipfs','solc'])
        self.assertEqual(prefix+aux,code)

    def test_valid_solc_only_cbor(self):
        info,_,_ = d.trailer(self.cbor(b'\xa1\x64solc\x43\x00\x08\x1c'))
        self.assertEqual(info['keys'],['solc'])

    def test_malformed_cbor_refuses(self):
        payloads = [b'\xbf\xff', b'\xa1\x64solc\x63abc', b'\xa1\x64solc\x43\x00\x08',
                    b'\xa2\x64solc\x43\x00\x08\x1c\x64solc\x43\x00\x08\x1c',
                    b'\xa2\x64solc\x43\x00\x08\x1c\x67unknown\x00',
                    b'\xa1\x64solc\x58\x03\x00\x08\x1c',
                    b'\xa1\x64solc\x43\x00\x08\x1c\x00']
        for payload in payloads:
            with self.subTest(payload_sha256=d.sha(payload)), self.assertRaises(d.Inconclusive):
                d.trailer(self.cbor(payload))
        with self.assertRaises(d.Inconclusive):
            d.trailer(self.cbor()[:-2]+b'\xff\xff')

    def test_trailer_equality_does_not_mean_prefix_equality(self):
        code = self.cbor()
        x = d.trailer(code)
        y = d.trailer(b'\x5b'+code)
        self.assertEqual(x[2],y[2])
        self.assertNotEqual(x[1],y[1])
        self.assertEqual(len(y[1])-len(x[1]),1)

    def test_instruction_alignment_respects_push_immediate(self):
        r = d.instruction_diff(b'\x60\x01\x00',b'\x60\x02\x00')
        self.assertEqual(r['status'],'PASS')
        self.assertEqual(r['original_middle_byte_range'],[0,2])
        self.assertEqual(r['candidate_middle_byte_range'],[0,2])
        self.assertEqual(r['common_suffix_instruction_count'],1)

    def test_incomplete_push_is_explicitly_inconclusive(self):
        r = d.instruction_diff(b'\x60\x01\x7f\x00',b'\x60\x02\x7f\x00')
        self.assertEqual(r['status'],'INCONCLUSIVE')
        self.assertEqual(r['original_tail']['offset'],2)
        self.assertEqual(r['original_tail']['requested_instruction_bytes'],33)

    def test_unique_missing_and_duplicate_embeddings(self):
        self.assertEqual(d.embedding(b'xxabczz',b'abc')['runtime_offset'],2)
        self.assertEqual(d.embedding(b'xxabczzabc',b'abc')['status'],'INCONCLUSIVE')
        self.assertEqual(d.embedding(b'xxx',b'abc')['status'],'INCONCLUSIVE')

    def test_reference_ranges_and_overlap_refusal(self):
        a = {'deployedBytecode':{'immutableReferences':{'17':[{'start':2,'length':32}]}}}
        self.assertEqual(d.references(a,'deployedBytecode',100,80)[0]['start'],2)
        for size,meta in ((20,None),(100,30)):
            with self.assertRaises(d.Inconclusive):
                d.references(a,'deployedBytecode',size,meta)
        a['deployedBytecode']['immutableReferences']['17'][0]['start'] = True
        with self.assertRaises(d.Inconclusive):
            d.references(a,'deployedBytecode',100)

    def test_pin_mismatch_path_escape_and_symlink_refuse_before_json(self):
        with tempfile.TemporaryDirectory() as dirname:
            root = Path(dirname)
            (root/'input').write_bytes(b'{}')
            valid = {'path':'input','sha256':d.sha(b'{}')}
            manifest = {v:{k:copy.deepcopy(valid) for k in ('ledger_artifact','facet_artifact','ledger_source')} for v in ('original','candidate')}
            p = root/'manifest.json'
            for mutation in ({'path':'input','sha256':'0'*64}, {'path':'../outside','sha256':'0'*64}, {'path':'link','sha256':d.sha(b'{}')}):
                if mutation['path'] == 'link':
                    (root/'link').symlink_to(root/'input')
                manifest['original']['ledger_artifact'] = mutation
                p.write_text(json.dumps(manifest))
                with self.subTest(mutation=mutation['path']), self.assertRaises(d.Inconclusive):
                    d.analyze(p, d.sha(p.read_bytes()))


if __name__ == '__main__':
    unittest.main(verbosity=2)
