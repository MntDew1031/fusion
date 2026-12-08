#!/usr/bin/env python3
"""Exercise the real candidate path preflight without building or signing an app."""
import argparse
from pathlib import Path
import subprocess
import tempfile
import unittest

SCRIPT = Path(__file__).resolve().parent
parser = argparse.ArgumentParser()
parser.add_argument('--evidence-root', type=Path, required=True)
options, remaining = parser.parse_known_args()
options.evidence_root.mkdir(parents=True, exist_ok=True)

class CandidatePathTests(unittest.TestCase):
    def test_active_packaging_version_and_guard_are_consistent(self):
        check = subprocess.run(['/bin/bash', '-c', 'source "$1"; freeze_packaging_contract; verify_packaging_plist "$2"',
                                'contract-check', str(SCRIPT / 'packaging_common.sh'), str(SCRIPT.parent / 'Support/Info.plist')],
                               capture_output=True, text=True)
        self.assertEqual(check.returncode, 0, check.stdout + check.stderr)

    def setUp(self):
        fixture = tempfile.TemporaryDirectory(prefix='candidate-path-', suffix='.noindex', dir=options.evidence_root)
        self.addCleanup(fixture.cleanup)
        self.root = Path(fixture.name)

    def preflight(self, profile='private'):
        source = (SCRIPT / 'build_candidate.sh').read_text()
        start = source.index('dist_root=')
        end = source.index('runtime_source=', start)
        command = '''set -euo pipefail
source "$1/packaging_common.sh"
app_root="$2"
version="fixture"
build="261"
FUSION_RELEASE_PROFILE="$3"
''' + source[start:end] + '\nprintf "%s\\n" "$app_bundle" "$archive"\n'
        return subprocess.run(['/bin/bash', '-c', command, 'path-fixture', str(SCRIPT), str(self.root), profile],
                              text=True, capture_output=True)

    def test_new_candidate_and_archive_are_under_noindex(self):
        result = self.preflight()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.splitlines(), [
            str(self.root / 'dist/candidates.noindex/fixture-261/Fusion.app'),
            str(self.root / 'dist/candidates.noindex/Fusion-fixture-261.zip')])
        self.assertFalse((self.root / 'dist/candidates').exists())

    def test_public_candidate_has_separate_output_paths(self):
        result = self.preflight('public')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.splitlines(), [
            str(self.root / 'dist/candidates.noindex/fixture-261-public/Fusion.app'),
            str(self.root / 'dist/candidates.noindex/Fusion-fixture-261-public.zip')])

    def test_old_candidate_directory_is_untouched(self):
        old = self.root / 'dist/candidates/old/Fusion.app'
        old.mkdir(parents=True)
        marker = old / 'retained'
        marker.write_text('old candidate')
        before = marker.stat()
        result = self.preflight()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(marker.stat(), before)
        self.assertEqual(marker.read_text(), 'old candidate')
        self.assertTrue((self.root / 'dist/candidates.noindex').is_dir())

    def test_existing_new_candidate_is_not_reused(self):
        existing = self.root / 'dist/candidates.noindex/fixture-261'
        existing.mkdir(parents=True)
        result = self.preflight()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('already exists', result.stderr)

if __name__ == '__main__':
    unittest.main(argv=[__file__, *remaining])
