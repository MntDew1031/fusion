#!/usr/bin/env python3
"""Completed-update cleanup regression; only marked disposable /private/tmp roots.

Build the fixture helper separately with -D FUSION_UPDATER_FIXTURES, then pass
its absolute path. Never invokes production entry points, signing, or installation.
"""
import json
import os
from pathlib import Path
import plistlib
import subprocess
import sys
import tempfile
import unittest
import uuid


class CompletedCleanupTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix='m113-fixture-cleanup-', dir='/private/tmp')
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.root.chmod(0o700)
        (self.root/'OWNED-M113-FIXTURE').write_text('Disposable updater cleanup fixture\n')
        self.home = self.root/'home'
        self.profile = self.home/'Library/Application Support/com.obsidian-raven.fusion.mac.dev'
        self.app = self.root/'Applications/Fusion.app'
        for path in (self.profile, self.app/'Contents', self.root/'Updater'):
            path.mkdir(parents=True, mode=0o700)
        self.profile.chmod(0o700)
        self.work = self.root/('fusion-update-' + str(uuid.uuid4()))
        self.work.mkdir(mode=0o700)
        for name in ('Fusion.app', 'Updater', 'mount'):
            (self.work/name).mkdir(mode=0o700)
        (self.work/'update.dmg').write_bytes(b'fixture download')
        (self.work/'Updater/tool').write_bytes(b'fixture tools')
        self.write_version('1.0.1', 482)
        self.rollback = self.root/'Applications/.fusion-install.000001'
        (self.rollback/'payload.noindex/Fusion.app').mkdir(parents=True)
        (self.rollback/'payload.noindex/Fusion.app/keep').write_bytes(b'rollback')
        (self.profile/'chats-v2').mkdir()
        (self.profile/'chats-v2/keep').write_bytes(b'private user data')

    def write_version(self, version, build):
        (self.app/'Contents/Info.plist').write_bytes(plistlib.dumps({
            'CFBundleShortVersionString': version, 'CFBundleVersion': str(build)}))

    def run_helper(self, *args):
        return subprocess.run([HELPER, *map(str, args)], capture_output=True, text=True,
                              env={'PATH': '/usr/bin:/bin:/usr/sbin:/sbin', 'HOME': str(self.home)})

    def mark_completed(self):
        result = self.run_helper('--fixture-complete-work', self.root, self.work, '1.0.1', '482')
        self.assertEqual(result.returncode, 0, result.stderr)

    def cleanup(self, interruption='none'):
        return self.run_helper('--fixture-clean-completed', self.root, interruption)

    def assert_preserved(self):
        self.assertEqual((self.rollback/'payload.noindex/Fusion.app/keep').read_bytes(), b'rollback')
        self.assertEqual((self.profile/'chats-v2/keep').read_bytes(), b'private user data')

    def test_shell_success_cleans_after_release_and_cleanup_failure_keeps_success(self):
        script = Path(__file__).resolve().parent/'update_candidate.sh'
        result = subprocess.run(['/bin/bash', '-c', r'''source "$1"
updater_release_profile_locks() { printf 'profile released\n'; }
installer_release_lock() { printf 'installer released\n'; }
updater_native() { printf 'native %s\n' "$1"; return 1; }
updater_trash_work() { printf 'unexpected Trash\n'; return 1; }
updater_apply_cleanup 0
''', 'fixture', str(script)], capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.splitlines(), [
            'profile released', 'installer released', 'native --clean-completed'])
        self.assertIn('retained for a later launch', result.stderr)

    def test_shell_records_verified_publication_before_relaunch(self):
        script = Path(__file__).resolve().parent/'update_candidate.sh'
        result = subprocess.run(['/bin/bash', '-c', r'''set -e
source "$1"
FUSION_INSTALL_PATH="$2/Applications/Fusion.app"
updater_install_location() { :; }
updater_compare_resources() { :; }
updater_native() { printf 'native %s\n' "$1"; }
updater_release_profile_locks() { printf 'profile released\n'; }
installer_release_lock() { printf 'installer released\n'; }
updater_relaunch() { printf 'relaunched\n'; }
installer_publish() {
  printf 'publication verified\n'
  installer_before_lock_release
  installer_release_lock
}
updater_publish_locked "$3" 1.0.1 482 "$2" '' '' 11111111-1111-1111-1111-111111111111
''', 'fixture', str(script), str(self.root), str(self.work)], capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.splitlines(), [
            'publication verified', 'native --complete-work', 'profile released',
            'relaunched', 'installer released', 'profile released',
            'installer released', 'native --clean-completed'])

    def test_finished_work_is_removed_without_accessing_trash(self):
        # No Trash exists. Successful cleanup must not need protected Trash access.
        self.mark_completed()
        result = self.cleanup()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertFalse(self.work.exists())
        self.assertFalse((self.home/'.Trash').exists())
        self.assert_preserved()

    def test_restart_after_completion_record_removes_only_completed_work(self):
        other = self.root/('fusion-update-' + str(uuid.uuid4()))
        other.mkdir(mode=0o700)
        (other/'keep').write_bytes(b'unmarked')
        self.mark_completed()  # Publisher exits here: cleanup has never run.
        self.assertTrue(self.work.exists())
        result = self.cleanup()  # A separate process represents the next launch.
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertFalse(self.work.exists())
        self.assertEqual((other/'keep').read_bytes(), b'unmarked')
        self.assertEqual(list(self.profile.glob('update-completed-*.json')), [])
        self.assert_preserved()

    def test_crash_after_removal_before_receipt_retirement_retries_idempotently(self):
        self.mark_completed()
        result = self.cleanup('after-work')
        self.assertEqual(result.returncode, 86, result.stderr)
        self.assertFalse(self.work.exists())
        self.assertEqual(len(list(self.profile.glob('update-completed-*.json'))), 1)
        result = self.cleanup()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(list(self.profile.glob('update-completed-*.json')), [])
        self.assert_preserved()

    def test_rollback_or_replaced_work_and_unknown_entries_are_retained(self):
        self.mark_completed()
        self.write_version('1.0.0', 481)
        self.assertNotEqual(self.cleanup().returncode, 0)
        self.assertTrue(self.work.exists())
        self.write_version('1.0.1', 482)
        original = self.work.with_name('original-work')
        self.work.rename(original)
        self.work.mkdir(mode=0o700)
        (self.work/'update.dmg').write_bytes(b'replacement')
        self.assertNotEqual(self.cleanup().returncode, 0)
        self.assertEqual((self.work/'update.dmg').read_bytes(), b'replacement')
        self.work.rename(self.work.with_name('replacement-work'))
        original.rename(self.work)
        (self.work/'unrecognized-user-file').write_bytes(b'keep')
        self.assertNotEqual(self.cleanup().returncode, 0)
        self.assertEqual((self.work/'unrecognized-user-file').read_bytes(), b'keep')
        self.assert_preserved()

    def test_substituted_known_entry_is_retained(self):
        self.mark_completed()
        (self.work/'Updater').rename(self.work/'Updater-original')
        # Move original out of the work allowlist, then substitute the same name.
        (self.work/'Updater-original').rename(self.root/'original-tools')
        (self.work/'Updater').mkdir(mode=0o700)
        (self.work/'Updater/keep').write_bytes(b'unknown replacement')
        self.assertNotEqual(self.cleanup().returncode, 0)
        self.assertEqual((self.work/'Updater/keep').read_bytes(), b'unknown replacement')
        self.assertTrue((self.work/'update.dmg').exists())
        self.assert_preserved()

    def test_authenticated_newer_build_retires_older_completed_staging(self):
        self.mark_completed()
        self.app.rename(self.root/'previous-install')
        (self.app/'Contents').mkdir(parents=True)
        self.write_version('1.0.2', 483)
        result = self.cleanup()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertFalse(self.work.exists())
        self.assert_preserved()

    def test_same_release_replacement_does_not_authorize_cleanup(self):
        self.mark_completed()
        self.app.rename(self.root/'previous-install')
        (self.app/'Contents').mkdir(parents=True)
        self.write_version('1.0.1', 482)
        self.assertNotEqual(self.cleanup().returncode, 0)
        self.assertTrue(self.work.exists())

    def test_inserted_descendant_is_preserved_before_any_removal(self):
        self.mark_completed()
        (self.work/'Updater/unknown').write_bytes(b'unknown descendant')
        self.assertNotEqual(self.cleanup().returncode, 0)
        self.assertEqual((self.work/'Updater/unknown').read_bytes(), b'unknown descendant')
        self.assertTrue((self.work/'update.dmg').exists())
        self.assert_preserved()

    def test_descendant_inserted_after_snapshot_is_retained_during_traversal(self):
        self.mark_completed()
        result = self.cleanup('insert-before-remove')
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual((self.work/'Updater/late').read_bytes(), b'late unowned fixture')
        self.assertEqual(len(list(self.profile.glob('update-completed-*.json'))), 1)
        self.assert_preserved()

    def test_partial_removal_retries_with_matching_descendants_only(self):
        self.mark_completed()
        (self.work/'Updater/tool').unlink()
        (self.work/'update.dmg').unlink()
        result = self.cleanup()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertFalse(self.work.exists())
        self.assert_preserved()

    def test_active_installer_lock_defers_cleanup(self):
        self.mark_completed()
        lock = self.root/'Applications/.fusion-install.lock'
        lock.mkdir(mode=0o700)
        self.assertNotEqual(self.cleanup().returncode, 0)
        self.assertTrue(self.work.exists())
        lock.rmdir()
        self.assertEqual(self.cleanup().returncode, 0)
        self.assertFalse(self.work.exists())

    def test_unsafe_work_and_nonempty_mount_are_retained(self):
        self.mark_completed()
        (self.work/'mount/keep').write_bytes(b'possible mounted image')
        self.assertNotEqual(self.cleanup().returncode, 0)
        self.assertTrue((self.work/'mount/keep').exists())
        (self.work/'mount/keep').unlink()
        self.work.chmod(0o755)
        self.assertNotEqual(self.cleanup().returncode, 0)
        self.work.chmod(0o700)
        alias = self.root/('fusion-update-' + str(uuid.uuid4()))
        alias.symlink_to(self.work)
        self.assertNotEqual(self.run_helper('--fixture-trash-work', self.root, alias).returncode, 0)
        self.assertTrue(self.work.exists())
        self.assert_preserved()


if __name__ == '__main__':
    if len(sys.argv) < 2:
        raise SystemExit('usage: test_update_completed_cleanup.py /absolute/path/to/fixture-helper [-v]')
    HELPER = str(Path(sys.argv.pop(1)).resolve(strict=True))
    unittest.main()
