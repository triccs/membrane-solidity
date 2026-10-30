"""Lightweight lexical and frozen-pin controls; no child processes or compiler."""
import hashlib
import io
import importlib.util
from pathlib import Path
import sys
import tempfile
import unittest
from types import SimpleNamespace
from unittest.mock import patch

sys.dont_write_bytecode = True
spec = importlib.util.spec_from_file_location('source_inventory', Path(__file__).with_name('source_inventory.py'))
m = importlib.util.module_from_spec(spec)
spec.loader.exec_module(m)


class Controls(unittest.TestCase):
    def parse(self, text, source='contracts/C.sol'):
        return m.declarations(source, text.encode())

    def test_comments_strings_nesting_do_not_create_or_hide_declarations(self):
        text = '''// contract Fake {}\n/* interface Fake2 { } */
        pragma solidity ^0.8.24;
        import {A as B} from "./contract Strange{}.sol";
        contract Real is Base(1, fn(2)) {
          string constant text = "} contract Fake3 { /* \\\"";
          function f() public { if (true) { uint[2] memory x; } }
        }
        interface Last {}'''
        self.assertEqual([(x['target'], x['kind']) for x in self.parse(text)],
                         [('contracts/C.sol:Real', 'concrete'), ('contracts/C.sol:Last', 'interface')])

    def test_all_kinds_empty_interface_and_constructor_only(self):
        ds = self.parse('''interface Empty {} library L {} abstract contract A {}
                         contract CuratorVaultInitCodeStore { constructor(bytes memory b) {
                           assembly { return(add(b, 32), mload(b)) }
                         } }''')
        self.assertEqual([d['kind'] for d in ds], ['interface', 'library', 'abstract', 'concrete'])
        self.assertEqual(ds[-1]['target'], 'contracts/C.sol:CuratorVaultInitCodeStore')

    def test_source_qualified_duplicates_remain_distinct(self):
        a = self.parse('interface Shared {}', 'contracts/A.sol')[0]['target']
        b = self.parse('interface Shared {}', 'contracts/B.sol')[0]['target']
        self.assertNotEqual(a, b)
        m.compare_targets([a, b], [b, a])
        with self.assertRaisesRegex(ValueError, 'duplicate declaration identity'):
            self.parse('interface Shared {} interface Shared {}')

    def test_nonsole_missing_and_extra_declarations_detected(self):
        observed = ['contracts/C.sol:A', 'contracts/C.sol:B']
        m.compare_targets(observed, observed)
        for candidate in [observed[:1], observed + ['contracts/C.sol:C'],
                          ['contracts/C.sol:A', 'contracts/Other.sol:B']]:
            with self.subTest(candidate=candidate), self.assertRaisesRegex(ValueError, 'inventory mismatch'):
                m.compare_targets(candidate, observed)
        with self.assertRaisesRegex(ValueError, 'duplicate frozen'):
            m.compare_targets(observed, [observed[0], observed[0]])

    def test_malformed_lexical_and_declaration_inputs_fail_closed(self):
        for text in ['/* unclosed', '*/ contract C {}', 'contract C { string s = "unclosed; }',
                     'contract C { string s = "bad\\q"; }', 'contract C { string s = "bad\\xZ0"; }',
                     'contract C { string s = "bad\nnewline"; }', 'contract C {',
                     'contract C { function f() public { uint[2) x; } }',
                     'contract {}', 'abstract interface I {}', 'abstract', 'contract C;',
                     'contract C is {}', 'contract C is B, {}', 'contract C is B. {}',
                     'contract function {}', 'contract C is uint {}', 'interface I is B(1) {}',
                     'library L is B {}', 'contract C {} extra', 'import "x"',
                     'import from "x";', 'import {A as} from "x";', 'pragma unknown 1;',
                     'import "x" contract C {};', 'contract C { contract Nested {} }']:
            with self.subTest(text=text), self.assertRaises(ValueError):
                self.parse(text)

    def test_supported_import_forms(self):
        for directive in ['import "x";', 'import "x" as X;',
                          'import * as X from "x";', 'import {A, B as C} from "x";']:
            with self.subTest(directive=directive):
                self.assertEqual(len(self.parse(directive + ' contract C {}')), 1)

    def test_unsupported_source_unit_constructs_refused(self):
        for text in ['struct S { uint n; }', 'enum E { X }', 'type T is uint;',
                     'function f() pure {}', 'uint constant K = 1;', 'using L for uint;',
                     'error E();', 'event E();', '# unsupported']:
            with self.subTest(text=text), self.assertRaises(ValueError):
                self.parse(text)

    def test_source_pin_mismatch_and_escape_refused(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory).resolve()
            source = root / 'contracts/C.sol'
            source.parent.mkdir()
            data = b'contract C {}'
            source.write_bytes(data)
            record = {'bytes': len(data), 'sha256': hashlib.sha256(data).hexdigest()}
            self.assertEqual(m.pinned_source(root, 'contracts/C.sol', record), data)
            source.write_bytes(b'contract D {}')  # Same size, different bytes.
            with self.assertRaisesRegex(ValueError, 'source pin mismatch'):
                m.pinned_source(root, 'contracts/C.sol', record)
            for identity in ['../contracts/C.sol', '/contracts/C.sol', 'contracts/../C.sol']:
                with self.subTest(identity=identity), self.assertRaisesRegex(ValueError, 'unsafe source'):
                    m.pinned_source(root, identity, record)

    def test_manifest_pin_mismatch_refused_before_parse(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / 'manifest.json'
            path.write_bytes(b'not JSON')
            with self.assertRaisesRegex(ValueError, 'manifest pin mismatch'):
                m.pinned_json(path, '0' * 64)

    def test_inputs_are_bounded_before_and_during_reads(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / 'oversized'
            path.write_bytes(b'0123456789')
            with patch.object(Path, 'open', side_effect=AssertionError('must not open')):
                with self.assertRaisesRegex(ValueError, 'file size bound'):
                    m.bounded_bytes(path, 8)
            # A racing file appears within bounds at stat but has grown at read.
            with io.BytesIO(b'0123456789') as stream:
                with patch.object(Path, 'stat', return_value=SimpleNamespace(st_size=8)), \
                     patch.object(Path, 'open', return_value=stream), \
                     patch.object(stream, 'read', wraps=stream.read) as read:
                    with self.assertRaisesRegex(ValueError, 'file size bound after read'):
                        m.bounded_bytes(path, 8)
                    read.assert_called_once_with(9)

    def test_full_expression_and_pragma_grammar_are_outside_scope(self):
        # Lexically balanced malformed Solidity demonstrates the explicit limit.
        for text in ['contract C is B(;) {}', 'pragma solidity 0.8.24||; contract C {}']:
            with self.subTest(text=text):
                self.assertEqual(len(self.parse(text)), 1)


if __name__ == '__main__':
    unittest.main()
