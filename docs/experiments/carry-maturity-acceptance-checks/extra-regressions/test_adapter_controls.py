"""Small pure adapter checks; root executes. No Forge or child process launches."""
import copy
import importlib.util
import json
from pathlib import Path
import tempfile
import unittest

ROOT = Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location('extra_adapter', ROOT/'run_extra_regressions.py')
a = importlib.util.module_from_spec(spec)
spec.loader.exec_module(a)


class AdapterControls(unittest.TestCase):
    def test_exact_diagnostic_delta(self):
        default = {'dynamic_test_linking': True, 'extra_output': [], 'remappings': ['x/=lib/x/']}
        native = dict(default, dynamic_test_linking=False)
        diagnostic = dict(native, extra_output=['storageLayout'])
        self.assertEqual(a.validate_config(default, native, diagnostic, default, native)['extra_output'], [[], ['storageLayout']])

    def test_other_config_and_missing_alias_refused(self):
        default = {'dynamic_test_linking': True, 'extra_output': [], 'remappings': ['x/=lib/x/']}
        native = dict(default, dynamic_test_linking=False)
        for changed in [dict(default, remappings=[]), dict(default, optimizer=False)]:
            with self.assertRaisesRegex(ValueError, 'frozen baseline'):
                a.validate_config(changed, native, dict(native, extra_output=['storageLayout']), default, native)
        with self.assertRaisesRegex(ValueError, 'only extra_output'):
            a.validate_config(default, native, dict(native, extra_output=['storageLayout', 'abi']), default, native)

    def test_selected_names_duplicate_and_workload_refused(self):
        prep = {'suites': [{'tests': [{'name': 'test_'+str(i), 'fuzz': i==0} for i in range(72)]}]}
        lines = ['[PASS] test_'+str(i)+'() '+('(runs: 256, median: 1)' if i==0 else '(gas: 1)') for i in range(72)]
        with tempfile.TemporaryDirectory() as tmp:
            p = Path(tmp)/'log'
            p.write_text('\n'.join(lines)+'\n')
            self.assertEqual(len(a.selected_results(p, prep)),72)
            for bad in [lines+[lines[1]], [lines[0].replace('runs: 256','runs: 255')]+lines[1:], lines[:-1]]:
                p.write_text('\n'.join(bad)+'\n')
                with self.assertRaises(ValueError):
                    a.selected_results(p, prep)

    def test_reviewed_sampled_deadline_boundary(self):
        helper = a.module(a.HELPER, a.HELPER_SHA, 'extra_control_deadline')
        now = [599.999]
        deadline = helper.SampledDeadline(lambda: 'sample', 0, 600, clock=lambda: now[0])
        self.assertEqual(deadline(),'sample')
        now[0] = 600
        with self.assertRaises(helper.SymbolicTimeout):
            deadline()


if __name__ == '__main__':
    unittest.main()
