"""Pure synthetic classifier controls; scanner stub is NOT parser-integrity evidence.

No Forge/compiler/helper subprocesses. Parent runs this file; author did not.
"""
import importlib.util
from pathlib import Path
import sys
import tempfile
from types import SimpleNamespace
import unittest

sys.dont_write_bytecode = True
ROOT = Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location('fault_classifier_under_test', ROOT/'run_case.py')
runner = importlib.util.module_from_spec(spec)
spec.loader.exec_module(runner)
NAMES = (
    'test_YoungFullClosePreservesHistoryAndEvents',
    'test_ExactExpiryFullClosePreservesHistoryAndEvents',
    'test_MatureFullClosePreservesHistoryAndEvents',
    'test_MixedPartiallyConsumedYoungFirstFullClose',
    'test_SameTimestampCloseRefillKeepsGraceAndCoalescesHistory',
    'test_LaterRefillPreservesHistoryAndDownstreamReceiptAttribution',
    'test_ExistingValidationAndCumulativeOverflowStillRevert',
    'testFuzz_BoundedLotModelFullCloseAndRefill',
)
# Explicit fixture expectations, not generated with runner.expected_reason().
CASES = (
    ('F01_omit_queue_reset', NAMES[0], 'assertion failed: 700 != 0'),
    ('F02_omit_mature_reset', NAMES[3], 'assertion failed: 700 != 0'),
    ('F03_wrong_maturity_event', NAMES[0],
     'assertion failed: 0x' + ('0'*63+'1'+'0'*128) + ' != 0x' + '0'*192),
    ('F04_restart_grace', NAMES[5], 'assertion failed: 1036900 != 100'),
    ('F05_do_not_coalesce_close_history', NAMES[4], 'assertion failed: 2 != 1'),
    ('F06_delete_physical_backing', NAMES[0], 'lot array pruned: 0 != 1'),
)
SUITE = ('Ran 8 tests for test/CarryFullCloseMaturityEquivalence.t.sol:'
         'CarryFullCloseMaturityEquivalenceTest')


def output(fail_name=None, reason=None, compiled=True):
    return (['Compiler run successful!'] if compiled else []) + [SUITE] + [
        ('[FAIL: '+reason+'] '+name+'() (gas: 1)' if name == fail_name
         else '[PASS] '+name+'() (gas: 1)') for name in NAMES] + ['Suite result: synthetic']


class ClassifierControls(unittest.TestCase):
    def classify(self, lines, control=None, exit_code=0, complete=True):
        # Deliberately assume a bounded scan verdict; exercise classifier only.
        guard = SimpleNamespace(scan_log_paths=lambda paths: {
            'log_parse_complete': complete, 'stubbed_scan': True})
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root/'forge.stdout').write_text('\n'.join(lines)+'\n')
            (root/'forge.stderr').write_text('')
            return runner.classify(root, control, exit_code, set(NAMES), guard)['classification']

    def test_positive_pass_and_nonzero_refusal(self):
        self.assertEqual(self.classify(output()), 'positive-pass')
        self.assertEqual(self.classify(output(), exit_code=1), 'positive-failed')

    def test_six_exact_expected_assertions(self):
        for identifier, detector, reason in CASES:
            with self.subTest(control=identifier):
                control = {'id': identifier, 'expected_detector': detector}
                self.assertEqual(self.classify(output(detector, reason), control, 1),
                                 'expected-assertion-observed')

    def test_wrong_reason_exit_and_detector_not_detected(self):
        for identifier, detector, reason in CASES:
            control = {'id': identifier, 'expected_detector': detector}
            other = next(name for name in NAMES if name != detector)
            for lines, code in [(output(detector, 'unrelated revert'), 1),
                                (output(detector, reason+' trailing text'), 1),
                                (output(detector, reason), 2),
                                (output(detector, reason), 0),
                                (output(other, reason), 1)]:
                with self.subTest(control=identifier, code=code, lines=lines):
                    self.assertNotEqual(self.classify(lines, control, code),
                                        'expected-assertion-observed')

    def test_missing_compile_success_or_names_inconclusive(self):
        identifier, detector, reason = CASES[0]
        control = {'id': identifier, 'expected_detector': detector}
        for lines in [output(detector, reason, compiled=False),
                      [line for line in output(detector, reason) if NAMES[1] not in line]]:
            self.assertEqual(self.classify(lines, control, 1), 'inconclusive')
        self.assertEqual(self.classify(output(), complete=False), 'inconclusive')

    def test_survivor_is_not_detection(self):
        for identifier, detector, _ in CASES:
            self.assertEqual(self.classify(output(), {'id': identifier,
                             'expected_detector': detector}), 'survived')

    def test_duplicate_and_unknown_names_fail_closed(self):
        lines = output()
        for bad in [lines[:-1]+[lines[2]]+[lines[-1]],
                    [line.replace(NAMES[1], 'test_Unexpected') for line in lines]]:
            with self.assertRaisesRegex(RuntimeError, 'duplicate/unexpected'):
                self.classify(bad)

    def test_wrong_suite_fail_closed(self):
        with self.assertRaisesRegex(RuntimeError, 'unexpected selected suite'):
            self.classify([line.replace('CarryFullCloseMaturityEquivalenceTest', 'WrongTest')
                           for line in output()])


if __name__ == '__main__':
    unittest.main()
