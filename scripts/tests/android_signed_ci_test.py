"""Keep offline signed Android suites in the debug workflow."""
from pathlib import Path
import unittest


class SignedWorkflowTest(unittest.TestCase):
    def test_signed_suites_are_scheduled(self):
        tests = Path(__file__).resolve().parent
        root = tests.parents[1]
        workflow = (root / '.github/workflows/android.yml').read_text(encoding='utf-8')
        commands = {line.strip() for line in workflow.splitlines()}
        for suite in tests.glob('android_signed_*_test.py'):
            with self.subTest(suite=suite.name):
                self.assertIn(f'python3 -IB {suite.relative_to(root).as_posix()}', commands)


if __name__ == '__main__':
    unittest.main()
