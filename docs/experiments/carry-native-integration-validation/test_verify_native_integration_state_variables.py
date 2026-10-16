#!/usr/bin/env python3
"""Synthetic schema controls only; no actual receipts/artifacts are modified."""
import copy
import importlib.util
import json
from pathlib import Path
import unittest

PATH = Path(__file__).with_name('verify_native_integration.py')
spec = importlib.util.spec_from_file_location('broader_verifier_schema_controls', PATH)
verifier = importlib.util.module_from_spec(spec)
spec.loader.exec_module(verifier)


class StateVariableSchemaControls(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.helper = verifier.module(verifier.HELPER, verifier.HELPER_SHA,
                                     'published_schema_control_helper', {'checked_files': {}})

    def fixture(self, name):
        raw = {'settings': {'compilationTarget': {verifier.SUITES[name][0]: name}, 'remappings': []},
               'output': {'abi': [], 'userdoc': {},
                          'devdoc': {'stateVariables': copy.deepcopy(verifier.STATE_VARIABLE_DOCS[name])}}}
        typed = copy.deepcopy(raw)
        del typed['output']['devdoc']['stateVariables']
        return {'metadata': typed, 'rawMetadata': json.dumps(raw, ensure_ascii=False)}

    def reconcile(self, artifact, name):
        adapted, changes = verifier.state_variable_metadata_adapter(artifact, name)
        self.helper.metadata(adapted)
        return adapted, changes

    def test_exact_three_maps_reconcile_without_mutating_input_or_raw(self):
        for name in verifier.STATE_VARIABLE_DOCS:
            with self.subTest(name=name):
                artifact = self.fixture(name)
                before = copy.deepcopy(artifact)
                adapted, changes = self.reconcile(artifact, name)
                self.assertEqual(artifact, before)
                self.assertEqual(adapted['rawMetadata'], before['rawMetadata'])
                self.assertIsNot(adapted, artifact)
                self.assertEqual(len(changes), 1)
                self.assertEqual(changes[0]['path'], '$.output.devdoc.stateVariables')

    def test_raw_map_mutation_rejected_for_each_target(self):
        for name in verifier.STATE_VARIABLE_DOCS:
            with self.subTest(name=name):
                artifact = self.fixture(name)
                raw = json.loads(artifact['rawMetadata'])
                entry = next(iter(raw['output']['devdoc']['stateVariables'].values()))
                entry['details'] += ' MUTATED'
                artifact['rawMetadata'] = json.dumps(raw)
                with self.assertRaisesRegex(ValueError, 'exact observed raw map'):
                    self.reconcile(artifact, name)

    def test_typed_present_equal_or_conflicting_is_not_repaired(self):
        for name in verifier.STATE_VARIABLE_DOCS:
            for value in (copy.deepcopy(verifier.STATE_VARIABLE_DOCS[name]), {}):
                with self.subTest(name=name, value=value):
                    artifact = self.fixture(name)
                    artifact['metadata']['output']['devdoc']['stateVariables'] = value
                    with self.assertRaisesRegex(ValueError, 'present/malformed'):
                        self.reconcile(artifact, name)

    def test_wrong_compilation_target_rejected(self):
        for name in verifier.STATE_VARIABLE_DOCS:
            for side in ('metadata', 'rawMetadata'):
                with self.subTest(name=name, side=side):
                    artifact = self.fixture(name)
                    value = json.loads(artifact[side]) if side == 'rawMetadata' else artifact[side]
                    value['settings']['compilationTarget'] = {'test/Other.t.sol': name}
                    artifact[side] = json.dumps(value) if side == 'rawMetadata' else value
                    with self.assertRaisesRegex(ValueError, 'compilation target differs'):
                        self.reconcile(artifact, name)

    def test_unrelated_difference_still_fails_strict_metadata(self):
        for name in verifier.STATE_VARIABLE_DOCS:
            with self.subTest(name=name):
                artifact = self.fixture(name)
                artifact['metadata']['settings']['unapproved'] = True
                with self.assertRaisesRegex(ValueError, 'disagree beyond approved'):
                    self.reconcile(artifact, name)

    def test_unrelated_target_omission_is_not_repaired(self):
        artifact = self.fixture('CS3CoverageGasTest')
        adapted, changes = verifier.state_variable_metadata_adapter(artifact, 'CdpTest')
        self.assertIs(adapted, artifact)
        self.assertEqual(changes, [])
        with self.assertRaisesRegex(ValueError, 'disagree beyond approved'):
            self.helper.metadata(adapted)

    def test_malformed_typed_devdoc_rejected(self):
        artifact = self.fixture('CS3CoverageGasTest')
        artifact['metadata']['output']['devdoc'] = []
        with self.assertRaisesRegex(ValueError, 'present/malformed'):
            self.reconcile(artifact, 'CS3CoverageGasTest')


if __name__ == '__main__':
    unittest.main()
