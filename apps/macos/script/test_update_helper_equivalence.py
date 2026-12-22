#!/usr/bin/env python3
"""Run the Python installer and Swift updater against the same synthetic fixtures."""
from contextlib import ExitStack, redirect_stdout
import hashlib
import io
import json
import os
from pathlib import Path
import select
import shutil
import stat
import subprocess
import sys
import tempfile
import unittest
import uuid

import installer_retention as retention
import test_installer_retention as retention_cases
import test_paired_update_backup as paired_cases
import test_private_root_cardinality as guard_cases


def native(*args, **kwargs):
    return subprocess.run([HELPER, *map(str, args)], text=True, capture_output=True, **kwargs)


def receipts_under(backups):
    return {
        path: (path.read_bytes(), stat.S_IMODE(path.stat().st_mode))
        for path in backups.glob('*/VERIFIED.json')
        if path.is_file() and not path.is_symlink()
    }


def decode_receipt(contents):
    try:
        return json.loads(contents)
    except ValueError:
        return contents


class GuardEquivalence(guard_cases.GuardFixture):
    def compare(self, home, build, paired=None, retire=False, check_scoped=False):
        args = ['--home', str(home), '--backups', str(self.backups), '--build', str(build)]
        if paired is not None:
            args += ['--paired-backup', str(paired)]
        if retire:
            args += ['--retire-legacy']
        if check_scoped:
            args += ['--check-scoped']
        original = receipts_under(self.backups)
        support = self.live('chats').parent
        legacy = sorted(support.glob('chats-legacy-*')) if not support.is_symlink() else []
        baseline = subprocess.run(['/usr/bin/python3', guard_cases.GUARD, *args],
                                  text=True, capture_output=True)
        expected = receipts_under(self.backups)
        # The only tree mutation permitted by the guard is the legacy rename.
        # Replay on the original inodes, including proofs bound to a live inode.
        original_locations = set(legacy)
        for path in legacy:
            if not os.path.lexists(path):
                self.assertIsNotNone(paired)
                shutil.move(paired/path.name, path)
                original_locations.remove(path)
                original_locations.add(paired/path.name)
        self.assertEqual(expected.keys(), original.keys())
        for path, (contents, mode) in original.items():
            if expected[path] != (contents, mode):
                path.write_bytes(contents)
                path.chmod(mode)
        result = native('--guard', *args)
        self.assertEqual(result.returncode, baseline.returncode, (baseline.stderr, result.stderr))
        self.assertEqual(result.stdout, baseline.stdout)
        self.assertEqual(receipts_under(self.backups).keys(), expected.keys())
        for path, (contents, mode) in receipts_under(self.backups).items():
            if expected[path] == original[path]:
                self.assertEqual((contents, mode), original[path])
            else:
                self.assertEqual((decode_receipt(contents), mode),
                                 (decode_receipt(expected[path][0]), expected[path][1]))
        for path in legacy:
            expected_location = paired/path.name if path not in original_locations else path
            self.assertTrue(os.path.lexists(expected_location), expected_location)
            if expected_location != path:
                self.assertFalse(os.path.lexists(path))
        return result

    def run_guard(self):
        return self.compare(self.home, 322)

    def run_migrated_guard(self, paired, retire=False, build=322):
        return self.compare(self.home, build, paired, retire)

    def run_scoped_check(self, paired):
        return self.compare(self.home, 322, paired, check_scoped=True)

    def test_relative_home_refused(self):
        result = self.compare('relative', 322)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('must be absolute', result.stderr)

    def test_per_server_journal_and_snapshot_are_unchanged(self):
        _, _, paired = self.retired_with_next_pair()
        suffix = hashlib.sha256(b'https://second.fusion.example').hexdigest()
        snapshot = f'.chat-sync-snapshot-{suffix}'
        artifacts = {
            'chat-sync-v1.json': b'{"fixture":"legacy"}\n',
            f'chat-sync-v1-{suffix}.json': b'{"fixture":"per-server"}\n',
            f'{snapshot}/page-000.json': b'{"fixture":"snapshot page"}\n',
        }
        for root in (paired, self.live('chats-v2').parent):
            (root/snapshot).mkdir(mode=0o700)
            for name, data in artifacts.items():
                (root/name).write_bytes(data)
                (root/name).chmod(0o600)
        self.run_migrated_guard(paired, retire=True, build=323).check_returncode()
        for root in (paired, self.live('chats-v2').parent):
            for name, data in artifacts.items():
                self.assertEqual((root/name).read_bytes(), data)


def tree_names(root):
    return {path.relative_to(root) for path in root.rglob('*')}


class RetentionEquivalence(retention_cases.RetentionFixture):
    def prune(self, build=322, displaced=None, paired=None):
        # Retention mutates both roots. Give each implementation a copy and
        # adjust only the receipt's path-to-self before applying the same plan.
        with tempfile.TemporaryDirectory(prefix='fusion-retention-reference-') as temporary:
            clone = Path(temporary).resolve()/'fixture'
            shutil.copytree(self.base, clone, symlinks=True)
            for path in (clone/'backups').glob('*/VERIFIED.json'):
                contents = path.read_text()
                path.write_text(contents.replace(str(self.base), str(clone)))

            def cloned(path):
                return None if path is None else clone/path.relative_to(self.base)

            output = io.StringIO()
            error = None
            with redirect_stdout(output):
                try:
                    retention.prune(cloned(self.applications), cloned(self.backups),
                                    build, cloned(displaced), cloned(paired))
                except (ValueError, OSError) as caught:
                    error = caught
            args = ['--applications', self.applications, '--backups', self.backups, '--build', build]
            if displaced is not None:
                args += ['--displaced', displaced]
            if paired is not None:
                args += ['--paired-backup', paired]
            result = native('--retention', *args)
            self.assertEqual(tree_names(self.base), tree_names(clone), result.stderr)
            self.assertEqual(sorted(result.stdout.splitlines()),
                             sorted(output.getvalue().replace(str(clone), str(self.base)).splitlines()))
            if error is not None:
                self.assertEqual(result.returncode, 1, (str(error), result.stderr))
                if isinstance(error, ValueError):
                    self.assertIn(str(error).replace(str(clone), str(self.base)), result.stderr)
                raise error
            self.assertEqual(result.returncode, 0, result.stderr)
            return result.stdout

    def test_symbolic_parent_refused(self):
        super().test_symbolic_parent_refused()
        result = native('--retention', '--applications', self.base/'alias',
                        '--backups', self.backups, '--build', 322)
        self.assertEqual(result.returncode, 1)


class PairedBackupEquivalence(paired_cases.PairedBackupTests):
    @classmethod
    def setUpClass(cls):
        cls.root = Path(tempfile.mkdtemp(prefix='m113-fixture-equivalence-', dir='/private/tmp'))
        (cls.root/'OWNED-M113-FIXTURE').write_text('Synthetic paired backup equivalence\n')
        (cls.root/'Updater').mkdir(mode=0o700)
        (cls.root/'Applications').mkdir(mode=0o700)
        print('Retained paired backup equivalence fixture:', cls.root)

    def setUp(self):
        # Existing fixture construction uses distinct homes. The helper
        # expects a fixed layout beneath the marked scratch root.
        self.fixture = Path(tempfile.mkdtemp(prefix='m113-fixture-paired-', dir='/private/tmp'))
        (self.fixture/'OWNED-M113-FIXTURE').write_text('Synthetic paired backup equivalence\n')
        (self.fixture/'Updater').mkdir(mode=0o700)
        super().setUp()
        home = self.fixture/'home'
        self.home.rename(home)
        self.home = home
        self.support = home/paired_cases.backup.SUPPORT
        (home/'Applications').rename(self.fixture/'Applications')
        self.app = self.fixture/'Applications/Fusion.app'
        print('Scratch fixture:', self.fixture)

    def test_opaque_backup_receipt_and_lock_exclusion(self):
        super().test_opaque_backup_receipt_and_lock_exclusion()
        backup = paired_cases.backup
        root = self.home/'Fusion-Recovery-Backups.noindex'
        baseline = next(root.glob('scoped-preinstall-400-*'))
        result = native('--fixture-backup', self.fixture, 401)
        self.assertEqual(result.returncode, 0, result.stderr)
        actual = Path(result.stdout.strip())
        self.assertEqual(actual.parent, root)
        expected = backup.verified_receipt(baseline, 'scoped opaque copies and metadata inventory')
        expected['backup'] = str(actual)
        self.assertEqual(backup.verified_receipt(actual, expected['privateValidation']), expected)
        for name in ('chats-v2', 'presentation', 'local-worker/tasks',
                     'device-profile.json', 'preferences/production-preferences.plist'):
            self.assertEqual(backup.inventory(actual/name), backup.inventory(baseline/name))
        with ExitStack() as held:
            backup.acquire_locks(backup.preservation_scope(self.home)[2], held)
            self.assertNotEqual(native('--fixture-backup', self.fixture, 402).returncode, 0)

    def test_native_backup_creates_missing_root(self):
        backups = self.home/'Fusion-Recovery-Backups.noindex'
        backups.rmdir()
        result = native('--fixture-backup', self.fixture, 401)
        self.assertEqual(result.returncode, 0, result.stderr)
        current = Path(result.stdout.strip())
        self.assertEqual(current.parent, backups)
        self.assertEqual(stat.S_IMODE(backups.stat().st_mode), 0o700)
        self.assertTrue((current/'VERIFIED.json').is_file())

    def test_private_symlink_and_hardlink_are_refused(self):
        super().test_private_symlink_and_hardlink_are_refused()
        self.assertNotEqual(native('--fixture-inventory', self.fixture,
                                   self.support/'chats-v2', 'private').returncode, 0)
        self.assertNotEqual(native('--fixture-copy', self.fixture, self.home/'symbolic',
                                   self.home/'copy').returncode, 0)
        self.assertFalse((self.home/'copy').exists())

    def test_symlink_lock_and_symbolic_parent_refused(self):
        super().test_symlink_lock_and_symbolic_parent_refused()
        active = self.support/'chats-v2'
        outside = self.fixture/'outside'
        active.rename(outside)
        active.symlink_to(outside)
        self.assertNotEqual(native('--fixture-backup', self.fixture, 401).returncode, 0)
        self.assertFalse(list((self.home/'Fusion-Recovery-Backups.noindex').iterdir()))

    def test_inherited_profile_locks_are_closed_before_relaunch(self):
        super().test_inherited_profile_locks_are_closed_before_relaunch()
        backup = paired_cases.backup
        with subprocess.Popen([HELPER, '--fixture-locks-inherited', str(self.fixture)],
                              stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                              stderr=subprocess.PIPE, text=True) as child:
            try:
                ready, _, _ = select.select([child.stdout], [], [], 10)
                self.assertTrue(ready, 'fixture helper did not report inherited locks')
                self.assertEqual(child.stdout.readline().strip(), '4')
                with self.assertRaises(BlockingIOError), ExitStack() as held:
                    backup.acquire_locks(backup.preservation_scope(self.home)[2], held)
            finally:
                _, errors = child.communicate(input='\n', timeout=10)
            self.assertEqual(child.returncode, 0, errors)
        with ExitStack() as held:
            self.assertEqual(len(backup.acquire_locks(backup.preservation_scope(self.home)[2], held)), 4)

    def test_resource_payload_tamper_refused(self):
        super().test_resource_payload_tamper_refused()
        left, right = self.home/'resources/Updater', self.home/'pinned/Updater'
        self.assertEqual(native('--compare-resources', left, right).returncode, 0)
        for name in ('helper', 'fusion-node', 'node-LICENSE'):
            source, target = left/name, right/name
            original = source.read_bytes()
            info = target.stat()
            target.write_bytes(bytes([original[0] ^ 1]) + original[1:])
            os.utime(target, ns=(info.st_atime_ns, info.st_mtime_ns))
            with self.subTest(resource=name):
                self.assertNotEqual(native('--compare-resources', left, right).returncode, 0)
            shutil.copy2(source, target)
            self.assertEqual(native('--compare-resources', left, right).returncode, 0)

    def test_failed_stage_moves_to_synthetic_trash_only(self):
        super().test_failed_stage_moves_to_synthetic_trash_only()
        work = self.fixture/('fusion-update-' + str(uuid.uuid4()))
        work.mkdir(mode=0o700)
        (work/'update.dmg').write_bytes(b'fixture')
        result = native('--fixture-trash-work', self.fixture, work)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertFalse(work.exists())
        self.assertEqual(len(list((self.home/'.Trash').glob(work.name + '-*'))), 1)
        self.assertNotEqual(native('--fixture-trash-work', self.fixture, self.support).returncode, 0)


if __name__ == '__main__':
    if len(sys.argv) < 2:
        raise SystemExit('usage: test_update_helper_equivalence.py /absolute/path/to/fixture-helper [-v]')
    HELPER = str(Path(sys.argv.pop(1)).resolve(strict=True))
    # TestLoader normally discovers the three derived cases, which rerun the
    # original assertions and add subprocess comparison on the copied paths.
    unittest.main()
