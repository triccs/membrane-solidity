"""Tiny synthetic graph controls; no compiler or child process."""
import copy
import importlib.util
from pathlib import Path
import sys
import unittest
sys.dont_write_bytecode = True
spec = importlib.util.spec_from_file_location('paired', Path(__file__).with_name('compare_paired_artifacts.py'))
m = importlib.util.module_from_spec(spec)
spec.loader.exec_module(m)


def fixture():
    return {'storage': [{'astId': 1, 'contract': 'C', 'label': 'x', 'slot': '0', 'offset': 0, 'type': 'S'}],
            'types': {'S': {'encoding': 'inplace', 'label': 'struct C.S', 'numberOfBytes': '32',
                            'members': [{'astId': 2, 'contract': 'C', 'label': 'a', 'slot': '0', 'offset': 0, 'type': 'U'}]},
                      'U': {'encoding': 'inplace', 'label': 'uint256', 'numberOfBytes': '32'}}}


class Controls(unittest.TestCase):
    def test_shared_nonsole_target_deletion_refused(self):
        targets = [{'target': 'contracts/C.sol:C' + str(i), 'sha256': str(i)} for i in range(142)]
        frozen = {'targets': targets}
        original = {item['target']: item['sha256'] for item in targets}
        candidate = set(original)
        removed = 'contracts/C.sol:C1'
        del original[removed]
        candidate.remove(removed)
        with self.assertRaises(ValueError): m.validate_inventory(original, candidate, frozen)

    def test_id_renaming_allowed_and_reported(self):
        a, b = fixture(), fixture()
        b['types']['T'] = b['types'].pop('S'); b['storage'][0]['type'] = 'T'
        b['storage'][0]['astId'] = 9
        r = m.compare_layout(a, b)
        self.assertEqual(r['type_bijection']['S'], 'T')
        self.assertEqual(len(r['ast_id_differences']), 1)

    def test_slot_member_type_and_unknown_field_changes_fail(self):
        a = fixture()
        for mutate in [lambda b: b['storage'][0].update(slot='1'),
                       lambda b: b['types']['S']['members'][0].update(label='changed'),
                       lambda b: b['types']['U'].update(numberOfBytes='16'),
                       lambda b: b['types']['U'].update(unexplained=True)]:
            b = copy.deepcopy(a); mutate(b)
            with self.assertRaises(ValueError): m.compare_layout(a, b)

    def test_member_order_fails(self):
        a = fixture(); member = dict(a['types']['S']['members'][0], label='b', slot='1')
        a['types']['S']['members'].append(member)
        b = copy.deepcopy(a); b['types']['S']['members'].reverse()
        with self.assertRaises(ValueError): m.compare_layout(a, b)

    def test_conflicting_forward_mapping_fails(self):
        a = fixture(); a['storage'].append(dict(a['storage'][0], label='y', slot='1'))
        b = copy.deepcopy(a); b['types']['V'] = dict(b['types']['S']); b['storage'][1]['type'] = 'V'
        with self.assertRaises(ValueError): m.compare_layout(a, b)

    def test_conflicting_reverse_mapping_fails(self):
        a = fixture(); a['types']['V'] = copy.deepcopy(a['types']['U'])
        a['types']['S']['members'].append(dict(a['types']['S']['members'][0], label='b', slot='1', type='V'))
        b = copy.deepcopy(a); del b['types']['V']; b['types']['S']['members'][1]['type'] = 'U'
        with self.assertRaises(ValueError): m.compare_layout(a, b)


if __name__ == '__main__': unittest.main()
