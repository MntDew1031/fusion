"""Actual local Git tree checks; no network or changes to the source checkout."""
from pathlib import Path
import os
import shutil
import subprocess
import tempfile
import unittest


class PreparedTreeTests(unittest.TestCase):
    def test_existing_tree_is_exact_and_real_index_is_preserved(self):
        source = Path(__file__).resolve().parents[2]
        upstream = source / '.build-deps/SwiftTerm'
        self.assertTrue(upstream.is_dir(), 'Prepare the renderer dependency first.')
        with tempfile.TemporaryDirectory(prefix='fusion-renderer-verify-') as temporary:
            fixture = Path(temporary)
            shutil.copy2(source / 'prepare.py', fixture)
            shutil.copytree(source / 'Policy', fixture / 'Policy')
            command = ['python3', str(fixture / 'prepare.py'), '--clone-source', str(upstream)]
            environment = dict(os.environ, PYTHONOPTIMIZE='1')
            def run(verify=True):
                return subprocess.run(command + (['--verify-existing'] if verify else []),
                                      env=environment, capture_output=True)
            prepared_result = run(False)
            self.assertEqual(prepared_result.returncode, 0, prepared_result.stderr.decode(errors='replace'))
            prepared = fixture / '.build-deps/SwiftTerm'
            index = (prepared / '.git/index').read_bytes()
            self.assertEqual(run().returncode, 0)
            self.assertEqual((prepared / '.git/index').read_bytes(), index)

            original = prepared / 'Sources/SwiftTerm/Terminal.swift'
            contents = original.read_bytes()
            original.write_bytes(contents + b'\n// unexpected local change\n')
            self.assertNotEqual(run().returncode, 0, 'extra tracked modification admitted')
            original.write_bytes(contents)

            policy = prepared / 'Sources/SwiftTerm/TerminalControlPolicy.swift'
            contents = policy.read_bytes()
            policy.unlink()
            self.assertNotEqual(run().returncode, 0, 'missing added policy file admitted')
            policy.write_bytes(contents)

            extra = prepared / 'Sources/SwiftTerm/Unexpected.swift'
            extra.write_text('struct Unexpected {}\n')
            self.assertNotEqual(run().returncode, 0, 'extra untracked source admitted')
            with (prepared / '.git/info/exclude').open('a') as exclusions:
                exclusions.write('\nSources/SwiftTerm/Unexpected.swift\n')
            self.assertNotEqual(run().returncode, 0, 'ignored extra source admitted')
            extra.unlink()
            self.assertEqual(run().returncode, 0)
            self.assertEqual((prepared / '.git/index').read_bytes(), index)

            # Git may otherwise compare a different pristine worktree while
            # SwiftPM compiles this modified directory.
            pristine = fixture / 'pristine'
            shutil.copytree(prepared, pristine, ignore=shutil.ignore_patterns('.git'))
            config = ['git', '--git-dir=' + str(prepared / '.git'), 'config']
            subprocess.run(config + ['core.worktree', str(pristine)], check=True)
            original.write_bytes(original.read_bytes() + b'\n// consuming tree differs\n')
            self.assertNotEqual(run().returncode, 0, 'core.worktree redirected verification away from consuming source')
            environment['GIT_WORK_TREE'] = str(pristine)
            environment['GIT_DIR'] = str(prepared / '.git')
            self.assertNotEqual(run().returncode, 0, 'inherited Git redirection hid modified consuming source')
            original.write_bytes((pristine / 'Sources/SwiftTerm/Terminal.swift').read_bytes())
            self.assertEqual(run().returncode, 0)
            self.assertEqual((prepared / '.git/index').read_bytes(), index)


if __name__ == '__main__':
    unittest.main()
