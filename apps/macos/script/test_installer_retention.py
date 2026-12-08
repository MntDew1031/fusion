#!/usr/bin/env python3
"""Retention exercises disposable paths only; no app or real backup access."""
from contextlib import redirect_stdout
import io
import json
import os
from pathlib import Path
import tempfile
import unittest

import installer_retention as retention


class RetentionFixture(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix='fusion-retention-fixture-')
        self.addCleanup(self.temp.cleanup)
        self.base = Path(self.temp.name).resolve()
        self.applications = self.base/'Applications'
        self.backups = self.base/'backups'
        self.applications.mkdir()
        self.backups.mkdir()

    def backup(self, build, scoped=False, **fields):
        name = f'{"scoped-" if scoped else ""}preinstall-{build}-20261120T{build:06}Z'
        path = self.backups/name
        path.mkdir(mode=0o700)
        (path/'Fusion.app').mkdir()
        (path/'preferences').mkdir()
        (path/'preferences/nonsecret.plist').write_bytes(b'fixture')
        receipt = dict(status='verified', backup=str(path), allowlistedPreferenceSnapshot=True,
                       privateValidation=('scoped ' if scoped else '') + 'opaque copies and metadata inventory')
        receipt.update(fields)
        (path/'VERIFIED.json').write_text(json.dumps(receipt))
        return path

    def stage(self, number, bundle=True):
        path = self.applications/f'.fusion-install.{number:06}'
        (path/'payload.noindex').mkdir(parents=True)
        if bundle:
            (path/'payload.noindex/Fusion.app').mkdir()
            (path/'payload.noindex/Fusion.app/fixture').write_bytes(b'fixture')
        os.utime(path, ns=(number, number))
        return path

    def prune(self, build=322, displaced=None, paired=None):
        output = io.StringIO()
        with redirect_stdout(output):
            retention.prune(self.applications, self.backups, build, displaced, paired)
        return output.getvalue()

    def test_keeps_newest_displaced_app_and_prints_removed_paths(self):
        older, newer, empty = self.stage(1), self.stage(2), self.stage(3, bundle=False)
        output = self.prune(displaced=newer)
        self.assertTrue(newer.exists())
        self.assertFalse(older.exists())
        self.assertFalse(empty.exists())
        self.assertIn(str(older), output)
        self.assertIn(str(empty), output)
        self.assertNotIn(str(newer), output)

    def test_fresh_install_retains_newest_existing_displaced_bundle(self):
        older, newer = self.stage(1), self.stage(2)
        self.prune()
        self.assertFalse(older.exists())
        self.assertTrue(newer.exists())

    def test_retains_full_baseline_and_three_scoped_backups(self):
        older, full = self.backup(310), self.backup(321)
        scopes = [self.backup(build, scoped=True) for build in (318, 319, 320, 321, 322)]
        output = self.prune(paired=scopes[-1])
        self.assertFalse(older.exists())
        self.assertTrue(full.exists())
        self.assertEqual([path.exists() for path in scopes], [False, False, True, True, True])
        self.assertIn(str(older), output)

    def test_keeps_same_build_retry_baseline_and_future_backup(self):
        old, prior, current, future = [self.backup(build) for build in (310, 321, 322, 323)]
        self.prune()
        self.assertFalse(old.exists())
        self.assertTrue(prior.exists())
        self.assertTrue(current.exists())
        self.assertTrue(future.exists())

    def test_retention_preserves_transitive_retirement_and_chat_proof_backups(self):
        baseline = self.backup(310)
        self.backup(321)
        retired = self.backup(318, scoped=True, legacyChats={'comparedBackup': baseline.name})
        obsolete = self.backup(319, scoped=True)
        for build in (320, 321, 322):
            self.backup(build, scoped=True, legacyChatsRetired={'backup': retired.name})
        self.prune()
        self.assertTrue(baseline.exists())
        self.assertTrue(retired.exists())
        self.assertFalse(obsolete.exists())

    def test_pending_retirement_backups_are_retained(self):
        pending = self.backup(318, scoped=True)
        for build in (320, 321, 322):
            self.backup(build, scoped=True, legacyChatsRetirementPending={'backup': pending.name})
        self.prune()
        self.assertTrue(pending.exists())

    def test_unknown_paths_and_symbolic_roots_untouched(self):
        self.backup(321)
        outside = self.base/'outside'
        outside.mkdir()
        (outside/'keep').write_bytes(b'keep')
        (self.applications/'.fusion-install.ABCDEF').symlink_to(outside)
        (self.backups/'preinstall-300-20261120T000000Z').symlink_to(outside)
        unknown = self.applications/'.fusion-install.manual'
        unknown.mkdir()
        special = self.stage(3)
        (special/'not-owned').write_bytes(b'keep')
        lock = self.applications/'.fusion-install.lock'
        lock.mkdir()
        self.stage(4)
        self.prune()
        self.assertTrue((outside/'keep').exists())
        self.assertTrue(unknown.exists())
        self.assertTrue(special.exists())
        self.assertTrue(lock.exists())
        self.assertTrue((self.applications/'.fusion-install.ABCDEF').is_symlink())

    def test_obsolete_incomplete_backups_do_not_block_pruning(self):
        incomplete = self.backup(309)
        (incomplete/'VERIFIED.json').unlink()
        malformed = self.backup(308, scoped=True)
        (malformed/'VERIFIED.json').write_text('unfinished')
        obsolete = self.backup(310)
        self.backup(321)
        older, newer = self.stage(1), self.stage(2)
        self.prune()
        self.assertTrue(incomplete.exists())
        self.assertTrue(malformed.exists())
        self.assertFalse(obsolete.exists())
        self.assertFalse(older.exists())
        self.assertTrue(newer.exists())

    def test_unverified_newest_full_baseline_still_refuses_pruning(self):
        self.backup(310)
        newest = self.backup(321)
        (newest/'VERIFIED.json').unlink()
        older = self.stage(1)
        self.stage(2)
        with self.assertRaisesRegex(ValueError, 'verified newest guard baseline'):
            self.prune()
        self.assertTrue(older.exists())

    def test_unverified_newest_earlier_scoped_baseline_refuses_pruning(self):
        self.backup(320, scoped=True)
        earlier = self.backup(321, scoped=True)
        (earlier/'VERIFIED.json').unlink()
        paired = self.backup(322, scoped=True)
        with self.assertRaisesRegex(ValueError, 'verified newest guard baseline'):
            self.prune(paired=paired)

    def test_unverified_referenced_backup_still_refuses_pruning(self):
        dependency = self.backup(310)
        (dependency/'VERIFIED.json').unlink()
        self.backup(321)
        self.backup(322, scoped=True, legacyChats={'comparedBackup': dependency.name})
        with self.assertRaisesRegex(ValueError, 'unavailable backup'):
            self.prune()

    def test_nested_symbolic_link_is_unlinked_without_following(self):
        outside = self.base/'outside'
        outside.mkdir()
        (outside/'keep').write_bytes(b'keep')
        older = self.stage(1)
        (older/'payload.noindex/Fusion.app/link').symlink_to(outside)
        self.stage(2)
        self.prune()
        self.assertFalse(older.exists())
        self.assertEqual((outside/'keep').read_bytes(), b'keep')

    def test_missing_dependency_aborts_before_any_removal(self):
        older = self.stage(1)
        self.stage(2)
        old_backup = self.backup(310)
        self.backup(321)
        self.backup(322, scoped=True, legacyChats={'comparedBackup': 'missing'})
        with self.assertRaisesRegex(ValueError, 'unavailable backup'):
            self.prune()
        self.assertTrue(older.exists())
        self.assertTrue(old_backup.exists())

    def test_changed_root_identity_refuses_deletion(self):
        older = self.stage(1)
        self.stage(2)
        with retention.directory_descriptor(self.applications) as directory:
            with self.assertRaisesRegex(ValueError, 'identity changed'):
                retention.remove_tree(directory, older.name, [-1, -1])
        self.assertTrue(older.exists())

    def test_symbolic_parent_refused(self):
        alias = self.base/'alias'
        alias.symlink_to(self.applications)
        with self.assertRaises(OSError):
            retention.prune(alias, self.backups, 322)

    def test_retains_newest_backup_with_chats_even_outside_normal_window(self):
        baseline = self.backup(310, scoped=True)
        (baseline/'chats').mkdir()
        for build in (320, 321, 322):
            self.backup(build, scoped=True)
        self.prune()
        self.assertTrue(baseline.exists())


if __name__ == '__main__':
    unittest.main()
