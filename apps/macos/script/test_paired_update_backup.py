#!/usr/bin/env python3
"""Scratch-only regression checks. Fixtures are retained, never delete user data."""
from contextlib import ExitStack
import fcntl
import importlib.util
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import tempfile
import unittest
import uuid

spec = importlib.util.spec_from_file_location('paired_update_backup', Path(__file__).with_name('paired_update_backup.py'))
backup = importlib.util.module_from_spec(spec)
spec.loader.exec_module(backup)


class PairedBackupTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.root = Path(tempfile.mkdtemp(prefix='fusion-paired-update-tests.', dir='/private/tmp'))
        print('Retained paired backup fixtures:', cls.root)

    def setUp(self):
        self.home = self.root/uuid.uuid4().hex
        self.home.mkdir(mode=0o700)
        self.support = self.home/backup.SUPPORT
        self.support.mkdir(mode=0o700, parents=True)
        for name in ('presentation', 'chats-v2', 'local-worker/tasks'):
            (self.support/name).mkdir(mode=0o700, parents=True)
        for name in ('.profile.lock', 'presentation/.workspace-presentation.lock',
                     'chats-v2/.session.lock', 'chats-v2/.lock', 'device-profile.json',
                     'chats-v2/opaque-chat.json', 'local-worker/tasks/opaque-task.json'):
            (self.support/name).write_bytes(b'opaque synthetic data: not parsed\x00\xff')
            (self.support/name).chmod(0o600)
        (self.home/'Fusion-Recovery-Backups.noindex').mkdir(mode=0o700)
        preferences = self.home/'Library/Preferences'
        preferences.mkdir(mode=0o700)
        (preferences/'com.obsidian-raven.fusion.mac.app.plist').write_bytes(b'opaque non-plist fixture')
        (preferences/'com.obsidian-raven.fusion.mac.app.plist').chmod(0o600)
        self.app = self.home/'Applications/Fusion.app'
        (self.app/'Contents/MacOS').mkdir(parents=True)
        with (self.app/'Contents/Info.plist').open('wb') as stream:
            plistlib.dump(dict(CFBundleIdentifier='com.fusion.fixture.backup', CFBundleVersion='1',
                              CFBundleExecutable='Fixture', CFBundlePackageType='APPL'), stream)
        shutil.copyfile('/usr/bin/true', self.app/'Contents/MacOS/Fixture')
        (self.app/'Contents/MacOS/Fixture').chmod(0o755)
        subprocess.run(['/usr/bin/codesign', '--force', '--sign', '-', str(self.app)], check=True,
                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)

    def test_opaque_backup_receipt_and_lock_exclusion(self):
        roots, absent, paths = backup.preservation_scope(self.home)
        before = backup.inventory(self.support/'chats-v2')
        with ExitStack() as held:
            descriptors = backup.acquire_locks(paths, held)
            self.assertEqual(len(descriptors), 4)
            self.assertTrue(all(20 <= fd < 200 for fd in descriptors))
            with self.assertRaises(BlockingIOError), ExitStack() as second:
                backup.acquire_locks(paths, second)
            result = backup.create_backup(self.home, self.app, '400', roots, absent, len(descriptors))
        self.assertEqual(backup.inventory(result/'chats-v2'), before)
        self.assertEqual(backup.inventory(self.support/'chats-v2'), before)
        receipt = backup.verified_receipt(result, 'scoped opaque copies and metadata inventory')
        self.assertIs(receipt['preferenceValuesParsed'], False)
        self.assertEqual(receipt['chatV2SourceInode'], (self.support/'chats-v2').stat().st_ino)
        self.assertFalse((result/'accounts.json').exists())
        self.assertFalse((result/'subscriptions').exists())
        with ExitStack() as released:
            backup.acquire_locks(paths, released)

    def test_first_backup_creates_private_recovery_root(self):
        recovery = self.home/'Fusion-Recovery-Backups.noindex'
        recovery.rmdir()
        roots, absent, paths = backup.preservation_scope(self.home)
        with ExitStack() as held:
            descriptors = backup.acquire_locks(paths, held)
            result = backup.create_backup(self.home, self.app, '400', roots, absent, len(descriptors))
        self.assertEqual(result.parent, recovery)
        self.assertEqual(recovery.stat().st_mode & 0o777, 0o700)

    def test_unsafe_existing_recovery_root_refused(self):
        recovery = self.home/'Fusion-Recovery-Backups.noindex'
        recovery.rmdir()
        outside = self.home/'outside'
        outside.mkdir()
        recovery.symlink_to(outside, target_is_directory=True)
        roots, absent, paths = backup.preservation_scope(self.home)
        with ExitStack() as held:
            descriptors = backup.acquire_locks(paths, held)
            with self.assertRaises(OSError):
                backup.create_backup(self.home, self.app, '400', roots, absent, len(descriptors))

    def test_inherited_profile_locks_are_closed_before_relaunch(self):
        scripts = Path(__file__).resolve().parent
        probe = r"""
from contextlib import ExitStack
from pathlib import Path
import os,sys
sys.path.insert(0,sys.argv[1])
import paired_update_backup as p
home=Path(sys.argv[2]); scripts=Path(sys.argv[1])
with ExitStack() as held:
    paths=p.preservation_scope(home)[2]
    fds=p.acquire_locks(paths,held)
    for fd in fds: os.set_inheritable(fd,True)
    command='source "$1"; updater_lock_fds="$2"; updater_release_profile_locks; exec /usr/bin/python3 -I -B -c "$3" "$4" "$5"'
    check='from contextlib import ExitStack; from pathlib import Path; import sys; sys.path.insert(0,sys.argv[1]); import paired_update_backup as p; held=ExitStack(); p.acquire_locks(p.preservation_scope(Path(sys.argv[2]))[2],held); held.close()'
    os.execv('/bin/bash',['/bin/bash','-c',command,'lock-release',str(scripts/'update_candidate.sh'),' '.join(map(str,fds)),check,str(scripts),str(home)])
"""
        subprocess.run(['/usr/bin/python3', '-I', '-B', '-c', probe, str(scripts), str(self.home)], check=True)

    def test_private_symlink_and_hardlink_are_refused(self):
        source = self.support/'chats-v2/opaque-chat.json'
        os.link(source, self.support/'chats-v2/alias')
        with self.assertRaisesRegex(ValueError, 'hard link'):
            backup.inventory(self.support/'chats-v2')
        os.symlink(self.support/'device-profile.json', self.home/'symbolic')
        with self.assertRaises(ValueError):
            backup.copy_private(self.home/'symbolic', self.home/'copy')

    def test_symlink_lock_and_symbolic_parent_refused(self):
        (self.support/'extra').symlink_to(self.support/'chats-v2', target_is_directory=True)
        with self.assertRaises(OSError), ExitStack() as held:
            backup.acquire_locks([self.support/'extra/.lock'], held)

    def test_resource_payload_tamper_refused(self):
        left, right = self.home/'resources/Updater', self.home/'pinned/Updater'
        left.mkdir(parents=True); right.parent.mkdir()
        payloads = {
            'helper': b'public-resource',
            'fusion-node': b'synthetic-node-executable',
            'node-LICENSE': b'synthetic-node-license',
        }
        for name, contents in payloads.items():
            (left/name).write_bytes(contents)
        (left/'fusion-node').chmod(0o755)
        shutil.copytree(left, right, copy_function=shutil.copy2)
        backup.compare_resources(left, right)
        for name, original in payloads.items():
            target = right/name
            info = target.stat()
            target.write_bytes(bytes([original[0] ^ 1]) + original[1:])
            os.utime(target, ns=(info.st_atime_ns, info.st_mtime_ns))
            with self.subTest(resource=name), self.assertRaises(ValueError):
                backup.compare_resources(left, right)
            shutil.copy2(left/name, target)
            backup.compare_resources(left, right)

    def test_failed_stage_moves_to_synthetic_trash_only(self):
        (self.home/'.Trash').mkdir(mode=0o700)
        work = self.home/('fusion-update-' + str(uuid.uuid4()))
        work.mkdir(mode=0o700); (work/'update.dmg').write_bytes(b'fixture')
        backup.trash_work(work, self.home, self.home)
        self.assertFalse(work.exists())
        moved = list((self.home/'.Trash').iterdir())
        self.assertEqual(len(moved), 1)
        self.assertEqual((moved[0]/'update.dmg').read_bytes(), b'fixture')
        with self.assertRaises(ValueError):
            backup.trash_work(self.support, self.home, self.home)


if __name__ == '__main__':
    unittest.main()
