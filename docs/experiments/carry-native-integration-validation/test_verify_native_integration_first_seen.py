"""Parent-run synthetic copies only; never reads or changes an actual receipt."""
import importlib.util
from pathlib import Path
import tempfile
import unittest


class FirstSeenIdentityTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        source = Path(__file__).with_name('verify_native_integration.py')
        spec = importlib.util.spec_from_file_location('broader_first_seen_verifier', source)
        cls.verifier = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(cls.verifier)

    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix='carry-first-seen-control-')
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.report = {'checked_files': {}}

    def test_unchanged_repeat_preserves_first_identity(self):
        path = self.root / 'config.json'
        path.write_text('{"mode": "native"}\n')
        self.verifier.checked(path, self.report)
        first = dict(self.report['checked_files'][str(path.resolve())])
        self.verifier.checked(path, self.report)
        self.assertEqual(self.verifier.load(path, self.report), {'mode': 'native'})
        self.assertEqual(self.report['checked_files'][str(path.resolve())], first)
        self.assertEqual(len(self.report['checked_files']), 1)

    def test_changed_config_rejected_between_check_and_load(self):
        path = self.root / 'config.json'
        path.write_text('{"mode": "native"}\n')
        self.verifier.checked(path, self.report)
        first = dict(self.report['checked_files'][str(path.resolve())])
        path.write_text('{"mode": "forged"}\n')  # Same byte count, different hash.
        with self.assertRaisesRegex(ValueError, 'changed since first observation'):
            self.verifier.load(path, self.report)
        self.assertEqual(self.report['checked_files'][str(path.resolve())], first)

    def test_changed_log_rejected_between_check_and_stream(self):
        path = self.root / 'forge.stdout'
        path.write_text('[PASS] test_A()\n')
        self.verifier.checked(path, self.report)
        first = dict(self.report['checked_files'][str(path.resolve())])
        path.write_text('[FAIL] test_A()\n')  # Same byte count, different hash.
        with self.assertRaisesRegex(ValueError, 'changed since first observation'):
            list(self.verifier.log_lines([path], self.report))
        self.assertEqual(self.report['checked_files'][str(path.resolve())], first)

    def test_unchanged_log_repeat_streams_without_identity_replacement(self):
        path = self.root / 'forge.stdout'
        path.write_text('[PASS] test_A()\n')
        self.verifier.checked(path, self.report)
        original = self.report['checked_files'][str(path.resolve())]
        self.assertEqual(list(self.verifier.log_lines([path], self.report)), ['[PASS] test_A()'])
        self.assertIs(self.report['checked_files'][str(path.resolve())], original)


if __name__ == '__main__':
    unittest.main()
