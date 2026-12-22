#!/usr/bin/env python3
"""Disposable installer guard fixtures."""
import importlib.util
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest
from unittest import mock


GUARD = Path(__file__).with_name('private_root_cardinality.py')
ROOTS = ('chats', 'presentation', 'projects', 'source-saving',
         'local-worker/tasks', 'local-worker/tasks-v2', 'device-profile.json',
         'chatgpt-registration/registrations.json', 'accounts.json')


class GuardFixture(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix='fusion-cardinality-fixture-')
        self.addCleanup(self.temp.cleanup)
        self.base = Path(self.temp.name).resolve()
        self.home = self.base/'home'
        self.backups = self.base/'backups'
        self.home.mkdir()
        self.backups.mkdir()
        self.backup = self.make_backup(321, '20261114T200115Z')
        for root in ROOTS:
            self.populate(self.live(root), 4)
            self.populate(self.backup/root, 4)
        self.verify(self.backup)

    def live(self, root):
        if root.startswith('chatgpt-registration/'):
            return self.home/'Library/Application Support/Fusion/Subscriptions/ChatGPT/registrations.json'
        return self.home/'Library/Application Support/com.obsidian-raven.fusion.mac.dev'/root

    def populate(self, path, count):
        path.parent.mkdir(parents=True, exist_ok=True)
        if path.suffix == '.json':
            path.write_bytes(b'fixture')
        else:
            path.mkdir(exist_ok=True)
            for child in path.iterdir():
                child.unlink()
            for index in range(count - 1):
                (path/f'entry-{index}').write_bytes(b'fixture')

    def make_backup(self, build, stamp):
        path = self.backups/f'preinstall-{build}-{stamp}'
        path.mkdir()
        (path/'Fusion.app/Contents/MacOS').mkdir(parents=True)
        (path/'Fusion.app/Contents/MacOS/FusionMac').write_bytes(b'fixture executable')
        (path/'preferences').mkdir()
        (path/'preferences/nonsecret.plist').write_bytes(b'fixture preferences')
        return path

    def verify(self, path, absent=()):
        import hashlib
        entry_count = sum(0 if root in absent else (1 if root.endswith('.json') else len(list((path/root).iterdir())) + 1) for root in ROOTS)
        receipt = dict(status='verified', backup=str(path),
                       executableSHA256=hashlib.sha256(b'fixture executable').hexdigest(),
                       privateRootCount=len(ROOTS) - len(absent), privateEntryCount=entry_count,
                       privateRootsAbsent=list(absent), allowlistedPreferenceSnapshot=True,
                       privateValidation='opaque copies and metadata inventory')
        (path/'VERIFIED.json').write_text(json.dumps(receipt))

    def run_guard(self):
        return subprocess.run(['/usr/bin/python3', str(GUARD), '--home', str(self.home),
                               '--backups', str(self.backups), '--build', '322'],
                              text=True, capture_output=True)

    def fresh_scoped_backup(self, build=322, stamp='20261114T211615Z'):
        self.backup.rename(self.backup.with_name('unavailable-' + self.backup.name))
        chats = self.live('chats')
        shutil.rmtree(chats)
        active = self.live('chats-v2')
        active.mkdir(mode=0o700)
        (active/'messages.jsonl').write_bytes(b'fixture journal')
        (active/'messages.jsonl').chmod(0o600)
        paired = self.backups/f'scoped-preinstall-{build}-{stamp}'
        paired.mkdir(mode=0o700)
        live_preferences = self.home/'Library/Preferences/com.obsidian-raven.fusion.mac.app.plist'
        live_preferences.parent.mkdir(parents=True, exist_ok=True)
        live_preferences.write_bytes(b'fixture preferences')
        shutil.copytree(self.backup.with_name('unavailable-' + self.backup.name)/'Fusion.app', paired/'Fusion.app')
        (paired/'preferences').mkdir(mode=0o700)
        shutil.copy2(live_preferences, paired/'preferences/production-preferences.plist')
        (paired/'preferences/production-preferences.plist').chmod(0o600)
        roots = ('chats-v2', 'presentation', 'projects', 'source-saving',
                 'local-worker/tasks', 'local-worker/tasks-v2', 'device-profile.json')
        entries = 0
        for root in roots:
            source, target = self.live(root), paired/root
            target.parent.mkdir(parents=True, exist_ok=True)
            if source.is_dir():
                shutil.copytree(source, target)
                entries += len(list(source.iterdir())) + 1
            else:
                shutil.copy2(source, target)
                entries += 1
        receipt = dict(status='verified', backup=str(paired), privateRootCount=len(roots),
                       privateEntryCount=entries, privateRootsAbsent=['chats'],
                       privateValidation='scoped opaque copies and metadata inventory', locksHeld=4,
                       excludedProtectedRoots=['subscriptions', 'account metadata'],
                       separateGuardBaseline='most recent earlier full paired backup',
                       opaquePreferenceBackup=True, preferenceValuesParsed=False,
                       chatV2SourceInode=active.stat().st_ino)
        (paired/'VERIFIED.json').write_text(json.dumps(receipt))
        return paired

    def test_fresh_install_uses_current_verified_scoped_backup(self):
        paired = self.fresh_scoped_backup()
        result = self.run_migrated_guard(paired)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn(str(paired), result.stdout)
        self.assertIn('Private-root scoped entries verified:', result.stdout)

    def test_second_fresh_install_update_uses_new_current_scoped_backup(self):
        earlier = self.fresh_scoped_backup(build=321)
        current = self.backups/'scoped-preinstall-322-20261115T211615Z'
        shutil.copytree(earlier, current)
        (current/'VERIFIED.json').write_text(json.dumps(dict(
            json.loads((earlier/'VERIFIED.json').read_text()), backup=str(current))))
        result = self.run_migrated_guard(current)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn(str(current), result.stdout)

    def test_damaged_newest_earlier_scoped_backup_refuses(self):
        earlier = self.fresh_scoped_backup(build=321)
        current = self.backups/'scoped-preinstall-322-20261115T211615Z'
        shutil.copytree(earlier, current)
        (current/'VERIFIED.json').write_text(json.dumps(dict(
            json.loads((earlier/'VERIFIED.json').read_text()), backup=str(current))))
        (earlier/'VERIFIED.json').unlink()
        result = self.run_migrated_guard(current)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('VERIFIED.json', result.stderr)

    def damaged_earlier_scoped(self, damage):
        earlier = self.fresh_scoped_backup(build=321)
        current = self.backups/'scoped-preinstall-322-20261115T211615Z'
        shutil.copytree(earlier, current)
        (current/'VERIFIED.json').write_text(json.dumps(dict(
            json.loads((earlier/'VERIFIED.json').read_text()), backup=str(current))))
        if damage == 'nested':
            (earlier/'presentation/entry-0').unlink()
        elif damage == 'root':
            shutil.rmtree(earlier/'presentation')
        elif damage == 'unsafe':
            (earlier/'presentation/entry-0').unlink()
            (earlier/'presentation/entry-0').symlink_to(self.live('presentation')/'entry-0')
        else:
            receipt = json.loads((earlier/'VERIFIED.json').read_text())
            receipt['privateEntryCount'] += 1
            (earlier/'VERIFIED.json').write_text(json.dumps(receipt))
        result = self.run_migrated_guard(current)
        self.assertNotEqual(result.returncode, 0, result.stderr)
        self.assertIn('earlier scoped backup', result.stderr)

    def test_newest_earlier_scoped_missing_nested_data_refuses(self):
        self.damaged_earlier_scoped('nested')

    def test_newest_earlier_scoped_missing_root_refuses(self):
        self.damaged_earlier_scoped('root')

    def test_newest_earlier_scoped_unsafe_child_refuses(self):
        self.damaged_earlier_scoped('unsafe')

    def test_newest_earlier_scoped_changed_totals_refuses(self):
        self.damaged_earlier_scoped('totals')

    def test_damaged_earlier_full_backup_still_refuses(self):
        paired = self.fresh_scoped_backup()
        damaged = self.make_backup(320, '20261113T200115Z')
        result = self.run_migrated_guard(paired)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('VERIFIED.json', result.stderr)

    def test_fresh_scoped_missing_or_shrunken_private_data_refused(self):
        paired = self.fresh_scoped_backup()
        self.live('presentation').rename(self.live('presentation').with_name('missing-presentation'))
        result = self.run_migrated_guard(paired)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('presentation disappeared', result.stderr)
        self.populate(self.live('presentation'), 1)
        result = self.run_migrated_guard(paired)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('presentation', result.stderr)

    def test_interrupted_fresh_backup_without_receipt_refuses(self):
        paired = self.fresh_scoped_backup()
        (paired/'VERIFIED.json').unlink()
        result = self.run_migrated_guard(paired)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('VERIFIED.json', result.stderr)

    def test_scoped_check_detects_same_size_changed_bytes_and_settings(self):
        paired = self.fresh_scoped_backup()
        self.assertEqual(self.run_migrated_guard(paired).returncode, 0)
        result = self.run_scoped_check(paired)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn('Private-root scoped entries verified:', result.stdout)
        entry = self.live('presentation')/'entry-0'
        entry.write_bytes(b'Fixture')
        copied = (paired/'presentation/entry-0').stat()
        os.utime(entry, ns=(copied.st_atime_ns, copied.st_mtime_ns))
        result = self.run_scoped_check(paired)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('differs', result.stderr)
        shutil.copy2(paired/'presentation/entry-0', entry)
        source = self.home/'Library/Preferences/com.obsidian-raven.fusion.mac.app.plist'
        source.write_bytes(b'Fixture preferences')
        copied = (paired/'preferences/production-preferences.plist').stat()
        os.utime(source, ns=(copied.st_atime_ns, copied.st_mtime_ns))
        result = self.run_scoped_check(paired)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('preferences', result.stderr)

    def test_fresh_scoped_wrong_chat_identity_refused(self):
        paired = self.fresh_scoped_backup()
        path = paired/'VERIFIED.json'
        receipt = json.loads(path.read_text())
        receipt['chatV2SourceInode'] += 1
        path.write_text(json.dumps(receipt))
        result = self.run_migrated_guard(paired)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('chats-v2 identity differs', result.stderr)

    def test_fresh_scoped_missing_citation_copy_refused(self):
        paired = self.fresh_scoped_backup()
        citation = self.live('local-citations-11111111-1111-1111-1111-111111111111')
        citation.mkdir(mode=0o700)
        result = self.run_migrated_guard(paired)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('citation roots differ', result.stderr)

    def migrated_chats(self):
        original = self.live('chats')
        retired = original.with_name('chats-legacy-1795135052724-6D8E9612-4A32-446D-9529-E2E138B675CE')
        original.rename(retired)
        active = self.live('chats-v2')
        active.mkdir(mode=0o700)
        journal = active/'messages.jsonl'
        journal.write_bytes(b'fixture journal')
        journal.chmod(0o600)
        paired = self.backups/'scoped-preinstall-322-20261114T211615Z'
        paired.mkdir(mode=0o700)
        shutil.copytree(self.backup/'Fusion.app', paired/'Fusion.app')
        shutil.copytree(self.backup/'preferences', paired/'preferences')
        shutil.copytree(active, paired/'chats-v2')
        info = active.stat()
        (paired/'VERIFIED.json').write_text(json.dumps(dict(
            backup=str(paired), status='verified', allowlistedPreferenceSnapshot=True,
            privateValidation='scoped opaque copies and metadata inventory',
            chatV2SourceInode=info.st_ino)))
        return retired, active, paired

    def run_migrated_guard(self, paired, retire=False, build=322):
        return subprocess.run(['/usr/bin/python3', str(GUARD), '--home', str(self.home),
                               '--backups', str(self.backups), '--build', str(build),
                               '--paired-backup', str(paired)] + (['--retire-legacy'] if retire else []),
                              text=True, capture_output=True)

    def run_scoped_check(self, paired, build=322):
        return subprocess.run(['/usr/bin/python3', str(GUARD), '--home', str(self.home),
                               '--backups', str(self.backups), '--build', str(build),
                               '--paired-backup', str(paired), '--check-scoped'],
                              text=True, capture_output=True)

    def prepare_retirement(self):
        retired, active, paired = self.migrated_chats()
        result = self.run_migrated_guard(paired)
        self.assertEqual(result.returncode, 0, result.stderr)
        earlier = self.newer_scoped_backup()
        receipt = json.loads((paired/'VERIFIED.json').read_text())
        receipt['backup'] = str(earlier)
        (earlier/'VERIFIED.json').write_text(json.dumps(receipt))
        return retired, active, paired, earlier

    def load_guard(self):
        sys.dont_write_bytecode = True
        spec = importlib.util.spec_from_file_location('guard_fixture', GUARD)
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        return module

    def test_retirement_moves_exact_tree_and_records_proof(self):
        retired, _, paired, earlier = self.prepare_retirement()
        info = retired.stat()
        original = (earlier/'VERIFIED.json').read_bytes()
        result = self.run_migrated_guard(paired, retire=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertFalse(retired.exists())
        self.assertEqual((paired/retired.name).stat().st_ino, info.st_ino)
        receipt = json.loads((paired/'VERIFIED.json').read_text())
        self.assertEqual(receipt['legacyChatsRetired'], dict(name=retired.name,
                         treeSHA256=receipt['legacyChats']['treeSHA256'], backup=paired.name))
        self.assertNotIn('legacyChatsRetirementPending', receipt)
        self.assertEqual((earlier/'VERIFIED.json').read_bytes(), original)
        self.assertIn(str(retired), result.stdout)

    def test_retirement_requires_newest_earlier_proof(self):
        retired, _, paired = self.migrated_chats()
        result = self.run_migrated_guard(paired, retire=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('no earlier scoped legacy chats proof', result.stderr)
        self.assertTrue(retired.exists())

    def test_retirement_proof_mismatch_preserves_live_tree(self):
        retired, _, paired, earlier = self.prepare_retirement()
        receipt = json.loads((earlier/'VERIFIED.json').read_text())
        receipt['legacyChats']['treeSHA256'] = '0' * 64
        (earlier/'VERIFIED.json').write_text(json.dumps(receipt))
        result = self.run_migrated_guard(paired, retire=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertTrue(retired.exists())
        self.assertNotIn('legacyChatsRetired', json.loads((paired/'VERIFIED.json').read_text()))

    def test_retirement_accepts_newest_byte_equivalent_baseline(self):
        retired, _, paired, earlier = self.prepare_retirement()
        newer = self.make_backup(321, '20261114T211000Z')
        for root in ROOTS:
            if root.endswith('.json'):
                (newer/root).parent.mkdir(parents=True, exist_ok=True)
                shutil.copy2(self.backup/root, newer/root)
            else:
                shutil.copytree(self.backup/root, newer/root)
        self.verify(newer)
        prior_proof = json.loads((earlier/'VERIFIED.json').read_text())['legacyChats']
        result = self.run_migrated_guard(paired, retire=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertFalse(retired.exists())
        proof = json.loads((paired/'VERIFIED.json').read_text())['legacyChats']
        self.assertNotEqual(proof['comparedBackup'], prior_proof['comparedBackup'])
        self.assertEqual(proof['comparedBackup'], newer.name)
        self.assertEqual(proof['treeSHA256'], prior_proof['treeSHA256'])

    def test_newest_scoped_without_proof_cannot_fall_back_for_retirement(self):
        retired, _, paired, _ = self.prepare_retirement()
        newer = self.backups/'scoped-preinstall-321-20261114T211000Z'
        shutil.copytree(paired, newer)
        receipt = json.loads((newer/'VERIFIED.json').read_text())
        receipt['backup'] = str(newer)
        del receipt['legacyChats']
        (newer/'VERIFIED.json').write_text(json.dumps(receipt))
        result = self.run_migrated_guard(paired, retire=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('newest earlier scoped legacy chats proof differs', result.stderr)
        self.assertTrue(retired.exists())

    def test_absent_without_retirement_receipt_refused(self):
        retired, _, paired, _ = self.prepare_retirement()
        retired.rename(retired.with_name('missing-tree'))
        result = self.run_migrated_guard(paired, retire=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('no legacy chats retirement', result.stderr)

    def test_already_retired_carries_proof_across_two_installs(self):
        retired, _, paired, _ = self.prepare_retirement()
        result = self.run_migrated_guard(paired, retire=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        retirement = json.loads((paired/'VERIFIED.json').read_text())['legacyChatsRetired']
        self.assertEqual(self.run_migrated_guard(paired, retire=True).returncode, 0)
        for build in (323, 324):
            newer = self.backups/f'scoped-preinstall-{build}-202611{build - 308:02}T211615Z'
            shutil.copytree(paired, newer, ignore=shutil.ignore_patterns('chats-legacy-*'))
            receipt = json.loads((newer/'VERIFIED.json').read_text())
            receipt['backup'] = str(newer)
            del receipt['legacyChatsRetired']
            del receipt['legacyChats']
            (newer/'VERIFIED.json').write_text(json.dumps(receipt))
            result = self.run_migrated_guard(newer, retire=True, build=build)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(json.loads((newer/'VERIFIED.json').read_text())['legacyChatsRetired'], retirement)
        self.assertFalse(retired.exists())

    def retired_with_next_pair(self):
        retired, _, paired, _ = self.prepare_retirement()
        result = self.run_migrated_guard(paired, retire=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        current = self.backups/'scoped-preinstall-323-20261115T211615Z'
        shutil.copytree(paired, current, ignore=shutil.ignore_patterns('chats-legacy-*'))
        receipt = json.loads((current/'VERIFIED.json').read_text())
        receipt['backup'] = str(current)
        del receipt['legacyChatsRetired']
        del receipt['legacyChats']
        (current/'VERIFIED.json').write_text(json.dumps(receipt))
        return paired/retired.name, paired, current

    def test_retired_receipt_accepts_historical_device_and_retries_with_mixed_formats(self):
        retired, source, current = self.retired_with_next_pair()
        source_path = source/'VERIFIED.json'
        receipt = json.loads(source_path.read_text())
        receipt['legacyChats']['device'] = retired.stat().st_dev + 1
        original = json.dumps(receipt)
        source_path.write_text(original)
        for _ in range(2):
            result = self.run_migrated_guard(current, retire=True, build=323)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertIn('verified legacy chats retirement', result.stdout)
        proof = json.loads((current/'VERIFIED.json').read_text())['legacyChats']
        self.assertNotIn('device', proof)
        self.assertEqual(proof['inode'], retired.stat().st_ino)
        self.assertEqual(source_path.read_text(), original)

    def test_reused_pair_accepts_historical_active_chat_device(self):
        _, active, paired = self.migrated_chats()
        receipt_path = paired/'VERIFIED.json'
        receipt = json.loads(receipt_path.read_text())
        receipt.pop('chatV2SourceInode', None)
        receipt['chatV2SourceIdentity'] = [active.stat().st_dev + 1, active.stat().st_ino]
        receipt_path.write_text(json.dumps(receipt))
        result = self.run_migrated_guard(paired)
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_reused_pair_refuses_malformed_or_conflicting_source_inode(self):
        _, active, paired = self.migrated_chats()
        receipt_path = paired/'VERIFIED.json'
        receipt = json.loads(receipt_path.read_text())
        info = active.stat()
        for fields in (
            {'chatV2SourceInode': True},
            {'chatV2SourceInode': info.st_ino + 1},
            {'chatV2SourceIdentity': [info.st_dev, info.st_ino + 1]},
            {'chatV2SourceIdentity': [info.st_dev]},
        ):
            with self.subTest(fields=fields):
                receipt_path.write_text(json.dumps(dict(receipt, **fields)))
                self.assert_migration_refused(paired, 'chats-v2 differs from the current paired backup')

    def test_live_retirement_accepts_old_device_in_earlier_and_current_proofs(self):
        retired, _, paired, earlier = self.prepare_retirement()
        device = retired.stat().st_dev + 1
        for path in (paired, earlier):
            receipt_path = path/'VERIFIED.json'
            receipt = json.loads(receipt_path.read_text())
            receipt['legacyChats']['device'] = device
            receipt_path.write_text(json.dumps(receipt))
        self.assertEqual(self.run_migrated_guard(paired).returncode, 0)
        result = self.run_migrated_guard(paired, retire=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertFalse(retired.exists())
        receipt = json.loads((paired/'VERIFIED.json').read_text())
        self.assertEqual(receipt['legacyChats']['device'], device)
        self.assertEqual(receipt['legacyChatsRetired']['backup'], paired.name)
    def test_retired_receipt_refuses_changed_inode_with_identical_tree(self):
        retired, _, current = self.retired_with_next_pair()
        sibling = retired.with_name('identical-copy')
        shutil.copytree(retired, sibling)
        self.assertNotEqual(retired.stat().st_ino, sibling.stat().st_ino)
        retired.rename(retired.with_name('original-tree'))
        sibling.rename(retired)
        result = self.run_migrated_guard(current, retire=True, build=323)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('retired legacy chats backup changed', result.stderr)

    def test_retired_receipt_refuses_other_current_volume(self):
        retired, _, current = self.retired_with_next_pair()
        guard = self.load_guard()
        fingerprint = guard.tree_fingerprint

        def other_volume(path):
            ids, digest = fingerprint(path)
            if path == retired:
                ids = [self.backups.stat().st_dev + 1, ids[1]]
            return ids, digest

        with mock.patch.object(guard, 'tree_fingerprint', side_effect=other_volume):
            with self.assertRaisesRegex(ValueError, 'legacy chats tree is outside the backup volume'):
                guard.guard(self.home, self.backups, 323, current, retire=True)

    def test_retired_receipt_missing_or_malformed_is_refused(self):
        _, source, current = self.retired_with_next_pair()
        receipt_path = source/'VERIFIED.json'
        receipt = json.loads(receipt_path.read_text())
        receipt_path.unlink()
        result = self.run_migrated_guard(current, retire=True, build=323)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('VERIFIED.json', result.stderr)
        receipt['legacyChats']['inode'] = True
        receipt_path.write_text(json.dumps(receipt))
        result = self.run_migrated_guard(current, retire=True, build=323)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('legacy chats retirement proof is malformed', result.stderr)

    def test_interrupted_retirement_recovers_before_and_after_rename(self):
        retired, _, paired, _ = self.prepare_retirement()
        guard = self.load_guard()
        with mock.patch.object(guard, 'rename_exclusive', side_effect=OSError('fixture interruption')):
            with self.assertRaisesRegex(OSError, 'fixture interruption'):
                guard.guard(self.home, self.backups, 322, paired, retire=True)
        self.assertTrue(retired.exists())
        self.assertIn('legacyChatsRetirementPending', json.loads((paired/'VERIFIED.json').read_text()))
        with mock.patch.object(guard, 'complete_retirement', side_effect=OSError('fixture interruption')):
            with self.assertRaisesRegex(OSError, 'fixture interruption'):
                guard.guard(self.home, self.backups, 322, paired, retire=True)
        self.assertFalse(retired.exists())
        result = self.run_migrated_guard(paired, retire=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn('legacyChatsRetired', json.loads((paired/'VERIFIED.json').read_text()))

    def test_interrupted_retirement_with_changed_backup_refused(self):
        retired, _, paired, _ = self.prepare_retirement()
        guard = self.load_guard()
        with mock.patch.object(guard, 'complete_retirement', side_effect=OSError('fixture interruption')):
            with self.assertRaises(OSError):
                guard.guard(self.home, self.backups, 322, paired, retire=True)
        (paired/retired.name/'entry-0').write_bytes(b'changed')
        result = self.run_migrated_guard(paired, retire=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('retired legacy chats backup changed', result.stderr)

    def test_retirement_does_not_run_when_other_root_missing(self):
        retired, _, paired, _ = self.prepare_retirement()
        self.live('presentation').rename(self.live('presentation').with_name('missing'))
        result = self.run_migrated_guard(paired, retire=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertTrue(retired.exists())

    def test_retirement_destination_collision_preserved(self):
        retired, _, paired, _ = self.prepare_retirement()
        (paired/retired.name).mkdir()
        result = self.run_migrated_guard(paired, retire=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('destination already exists', result.stderr)
        self.assertTrue(retired.exists())

    def test_exclusive_retirement_rename_never_replaces_late_collision(self):
        retired, _, paired, _ = self.prepare_retirement()
        guard = self.load_guard()
        original = guard.rename_exclusive
        def collision(source, destination, name):
            (paired/name).mkdir()
            original(source, destination, name)
        with mock.patch.object(guard, 'rename_exclusive', side_effect=collision):
            with self.assertRaises(FileExistsError):
                guard.guard(self.home, self.backups, 322, paired, retire=True)
        self.assertTrue(retired.exists())
        self.assertTrue((paired/retired.name).exists())

    def stopped_retry_pairs(self):
        _, completed, generated = self.retired_with_next_pair()
        completed_406 = self.backups/'scoped-preinstall-406-20261122T164841Z'
        retry = self.backups/'scoped-preinstall-407-20261122T174000Z'
        # Preserve the original retirement source as an independent older backup.
        shutil.copytree(completed, completed_406, ignore=shutil.ignore_patterns('chats-legacy-*'))
        receipt = json.loads((completed_406/'VERIFIED.json').read_text())
        receipt['backup'] = str(completed_406)
        (completed_406/'VERIFIED.json').write_text(json.dumps(receipt))
        generated.rename(retry)
        for root in ('presentation', 'projects', 'source-saving', 'local-worker/tasks',
                     'local-worker/tasks-v2', 'device-profile.json'):
            source, destination = self.live(root), retry/root
            destination.parent.mkdir(parents=True, exist_ok=True)
            if source.is_dir():
                shutil.copytree(source, destination)
            else:
                shutil.copy2(source, destination)
        receipt = json.loads((retry/'VERIFIED.json').read_text())
        receipt.update(backup=str(retry), privateRootCount=7, privateEntryCount=23,
                       privateRootsAbsent=['chats'], locksHeld=4, excludedProtectedRoots=['subscriptions', 'account metadata'],
                       separateGuardBaseline='most recent earlier full paired backup',
                       opaquePreferenceBackup=True, preferenceValuesParsed=False)
        del receipt['allowlistedPreferenceSnapshot']
        (retry/'preferences/nonsecret.plist').rename(retry/'preferences/production-preferences.plist')
        (retry/'VERIFIED.json').write_text(json.dumps(receipt))
        stopped = []
        for stamp in ('20261122T172403Z', '20261122T172950Z'):
            path = self.backups/f'scoped-preinstall-407-{stamp}'
            shutil.copytree(retry, path)
            (path/'VERIFIED.json').write_text(json.dumps(dict(receipt, backup=str(path))))
            stopped.append(path)
        return completed, completed_406, stopped, retry

    def test_stopped_407_pairs_do_not_mask_completed_406_retirement(self):
        _, completed, stopped, retry = self.stopped_retry_pairs()
        original = {path: (path/'VERIFIED.json').read_bytes() for path in stopped}
        result = self.run_migrated_guard(retry, retire=True, build=407)
        self.assertEqual(result.returncode, 0, result.stderr)
        carried = json.loads((retry/'VERIFIED.json').read_text())['legacyChatsRetired']
        self.assertEqual(carried, json.loads((completed/'VERIFIED.json').read_text())['legacyChatsRetired'])
        self.assertEqual({path: (path/'VERIFIED.json').read_bytes() for path in stopped}, original)

    def test_stopped_pairs_without_completed_earlier_retirement_still_refuse(self):
        source, completed, _, retry = self.stopped_retry_pairs()
        for path in (source, completed):
            path.rename(path.with_name('unavailable-' + path.name))
        result = self.run_migrated_guard(retry, retire=True, build=407)
        self.assertNotEqual(result.returncode, 0)
        self.assertNotIn('legacyChatsRetired', json.loads((retry/'VERIFIED.json').read_text()))

    def test_corrupt_stopped_receipt_refuses_even_with_completed_earlier_retirement(self):
        _, _, stopped, retry = self.stopped_retry_pairs()
        (stopped[-1]/'VERIFIED.json').write_text('{"status":')
        result = self.run_migrated_guard(retry, retire=True, build=407)
        self.assertNotEqual(result.returncode, 0)
        self.assertNotIn('legacyChatsRetired', json.loads((retry/'VERIFIED.json').read_text()))

    def test_valid_json_with_corrupt_stopped_inventory_still_refuses(self):
        _, _, stopped, retry = self.stopped_retry_pairs()
        path = stopped[-1]/'VERIFIED.json'
        receipt = json.loads(path.read_text())
        receipt['privateRootsAbsent'] = ['chats', 'unknown-root', 'chats']
        path.write_text(json.dumps(receipt))
        result = self.run_migrated_guard(retry, retire=True, build=407)
        self.assertNotEqual(result.returncode, 0)
        self.assertNotIn('legacyChatsRetired', json.loads((retry/'VERIFIED.json').read_text()))

    def test_already_retired_does_not_skip_newest_scoped_missing_retirement(self):
        _, _, paired, _ = self.prepare_retirement()
        self.assertEqual(self.run_migrated_guard(paired, retire=True).returncode, 0)
        newer = self.backups/'scoped-preinstall-323-20261115T211615Z'
        current = self.backups/'scoped-preinstall-324-20261116T211615Z'
        for path in (newer, current):
            shutil.copytree(paired, path, ignore=shutil.ignore_patterns('chats-legacy-*'))
            receipt = json.loads((path/'VERIFIED.json').read_text())
            receipt['backup'] = str(path)
            del receipt['legacyChatsRetired']
            (path/'VERIFIED.json').write_text(json.dumps(receipt))
        result = self.run_migrated_guard(current, retire=True, build=324)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('newest earlier scoped receipt has no legacy chats retirement', result.stderr)

    def test_carried_current_retirement_cannot_bypass_newest_earlier_receipt(self):
        _, _, paired, _ = self.prepare_retirement()
        self.assertEqual(self.run_migrated_guard(paired, retire=True).returncode, 0)
        newer = self.backups/'scoped-preinstall-323-20261115T211615Z'
        current = self.backups/'scoped-preinstall-324-20261116T211615Z'
        for path in (newer, current):
            shutil.copytree(paired, path, ignore=shutil.ignore_patterns('chats-legacy-*'))
            receipt = json.loads((path/'VERIFIED.json').read_text())
            receipt['backup'] = str(path)
            if path == newer:
                del receipt['legacyChatsRetired']
            (path/'VERIFIED.json').write_text(json.dumps(receipt))
        result = self.run_migrated_guard(current, retire=True, build=324)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('newest earlier scoped receipt has no legacy chats retirement', result.stderr)

    def test_same_pair_completed_retry_still_requires_prior_verified_tree_proof(self):
        _, _, paired, earlier = self.prepare_retirement()
        self.assertEqual(self.run_migrated_guard(paired, retire=True).returncode, 0)
        receipt = json.loads((earlier/'VERIFIED.json').read_text())
        receipt['legacyChats']['treeSHA256'] = '0' * 64
        (earlier/'VERIFIED.json').write_text(json.dumps(receipt))
        result = self.run_migrated_guard(paired, retire=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('newest earlier scoped legacy chats proof differs', result.stderr)

    def assert_migration_refused(self, paired, reason):
        result = self.run_migrated_guard(paired)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn(reason, result.stderr)

    def test_renamed_chats_with_identical_content_and_current_pair(self):
        retired, active, paired = self.migrated_chats()
        self.assertNotEqual((self.backup/'chats').stat().st_ino, retired.stat().st_ino)
        self.assertNotEqual((paired/'chats-v2').stat().st_ino, active.stat().st_ino)
        original_receipt = (self.backup/'VERIFIED.json').read_bytes()
        result = self.run_migrated_guard(paired)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn('verified legacy chats rename', result.stdout)
        self.assertIn('chats-v2 matches current paired backup', result.stdout)
        proof = json.loads((paired/'VERIFIED.json').read_text())['legacyChats']
        self.assertNotIn('device', proof)
        self.assertEqual(proof['inode'], retired.stat().st_ino)
        self.assertRegex(proof['treeSHA256'], r'^[a-f0-9]{64}$')
        self.assertEqual(proof['comparedBackup'], self.backup.name)
        self.assertEqual((self.backup/'VERIFIED.json').read_bytes(), original_receipt)

    def test_renamed_chats_changed_byte_refused(self):
        retired, _, paired = self.migrated_chats()
        (retired/'entry-0').write_bytes(b'Fixture')
        self.assert_migration_refused(paired, 'legacy chats tree differs')

    def test_renamed_chats_extra_file_refused(self):
        retired, _, paired = self.migrated_chats()
        (retired/'extra').touch()
        self.assert_migration_refused(paired, 'legacy chats tree differs')

    def test_renamed_chats_missing_file_refused(self):
        retired, _, paired = self.migrated_chats()
        (retired/'entry-0').unlink()
        self.assert_migration_refused(paired, 'legacy chats tree differs')

    def test_renamed_chats_mode_change_refused(self):
        retired, _, paired = self.migrated_chats()
        (retired/'entry-0').chmod(0o600)
        self.assert_migration_refused(paired, 'legacy chats tree differs')

    def test_symbolic_entry_in_legacy_chats_refused(self):
        retired, _, paired = self.migrated_chats()
        (retired/'link').symlink_to(retired/'entry-0')
        self.assert_migration_refused(paired, 'legacy chats contains a symlink or special file')

    def test_special_entry_in_legacy_chats_refused(self):
        retired, _, paired = self.migrated_chats()
        os.mkfifo(retired/'pipe')
        self.assert_migration_refused(paired, 'legacy chats contains a symlink or special file')

    def newer_scoped_backup(self):
        newer = self.backups/'scoped-preinstall-321-20261114T210000Z'
        newer.mkdir(mode=0o700)
        shutil.copytree(self.backup/'Fusion.app', newer/'Fusion.app')
        shutil.copytree(self.backup/'preferences', newer/'preferences')
        (newer/'VERIFIED.json').write_text(json.dumps(dict(
            backup=str(newer), status='verified', allowlistedPreferenceSnapshot=True,
            privateValidation='scoped opaque copies and metadata inventory')))
        return newer

    def test_earlier_chat_backup_used_when_newer_has_no_chats(self):
        _, _, paired = self.migrated_chats()
        self.newer_scoped_backup()
        result = self.run_migrated_guard(paired)
        self.assertEqual(result.returncode, 0, result.stderr)
        proof = json.loads((paired/'VERIFIED.json').read_text())['legacyChats']
        self.assertEqual(proof['comparedBackup'], self.backup.name)

    def test_older_backup_never_used_to_hide_changed_newer_chat_backup(self):
        _, _, paired = self.migrated_chats()
        newer = self.newer_scoped_backup()
        shutil.copytree(self.backup/'chats', newer/'chats')
        (newer/'chats'/'entry-0').write_bytes(b'Fixture')
        self.assert_migration_refused(paired, 'legacy chats tree differs')

    def test_unverified_newest_backup_with_chats_cannot_be_skipped(self):
        _, _, paired = self.migrated_chats()
        newer = self.newer_scoped_backup()
        shutil.copytree(self.backup/'chats', newer/'chats')
        (newer/'VERIFIED.json').unlink()
        self.assert_migration_refused(paired, 'VERIFIED.json')

    def test_accepted_rename_refuses_changed_identity_on_later_install(self):
        retired, active, paired = self.migrated_chats()
        first = self.run_migrated_guard(paired)
        self.assertEqual(first.returncode, 0, first.stderr)
        earlier = paired.with_name('scoped-preinstall-322-20261114T211614Z')
        paired.rename(earlier)
        earlier_receipt = earlier/'VERIFIED.json'
        proof = json.loads(earlier_receipt.read_text())
        proof['backup'] = str(earlier)
        earlier_receipt.write_text(json.dumps(proof))
        shutil.copytree(earlier, paired)
        proof['backup'] = str(paired)
        del proof['legacyChats']
        (paired/'VERIFIED.json').write_text(json.dumps(proof))
        result = self.run_migrated_guard(paired)
        self.assertEqual(result.returncode, 0, result.stderr)
        old_copy = self.backup/'chats'/'entry-0'
        old_copy.write_bytes(b'Fixture')
        self.assert_migration_refused(paired, 'legacy chats tree differs')
        old_copy.write_bytes(b'fixture')
        replacement = retired.with_name('replacement')
        shutil.copytree(retired, replacement)
        retired.rename(retired.with_name('former'))
        replacement.rename(retired)
        self.assert_migration_refused(paired, 'previously verified legacy chats directory identity changed')

    def test_proof_does_not_replace_a_receipt_changed_after_verification(self):
        _, active, paired = self.migrated_chats()
        sys.dont_write_bytecode = True
        spec = importlib.util.spec_from_file_location('guard_fixture', GUARD)
        guard = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(guard)
        for already_recorded in (False, True):
            with self.subTest(already_recorded=already_recorded):
                if already_recorded:
                    result = self.run_migrated_guard(paired)
                    self.assertEqual(result.returncode, 0, result.stderr)
                paired_identity, receipt, proof = guard.verify_chats_rename(active.parent, self.backups, 322, paired)
                receipt_path = paired/'VERIFIED.json'
                new_receipt = json.dumps(dict(receipt, audit=str(already_recorded)))
                receipt_path.write_text(new_receipt)
                with self.assertRaisesRegex(ValueError, 'current paired backup changed'):
                    guard.record_legacy_proof(paired, paired_identity, receipt, proof)
                self.assertEqual(receipt_path.read_text(), new_receipt)

    def test_two_legacy_chats_folders_refused(self):
        retired, _, paired = self.migrated_chats()
        shutil.copytree(retired, retired.with_name(
            'chats-legacy-1795135052725-6D8E9612-4A32-446D-9529-E2E138B675CE'))
        self.assert_migration_refused(paired, 'expected exactly one retired legacy chats directory')

    def test_missing_chats_v2_refused(self):
        _, active, paired = self.migrated_chats()
        active.rename(active.with_name('missing-chat-root'))
        self.assert_migration_refused(paired, 'expected private chats-v2 directory')

    def test_nonprivate_chats_v2_refused(self):
        _, active, paired = self.migrated_chats()
        active.chmod(0o755)
        self.assert_migration_refused(paired, 'expected private chats-v2 directory')

    def test_chats_v2_changed_since_paired_backup_refused(self):
        _, active, paired = self.migrated_chats()
        (active/'messages.jsonl').write_bytes(b'changed fixture journal')
        self.assert_migration_refused(paired, 'chats-v2 differs from the current paired backup')

    def test_rename_does_not_exempt_other_private_roots(self):
        _, _, paired = self.migrated_chats()
        self.live('presentation').rename(self.live('presentation').with_name('missing-presentation'))
        self.assert_migration_refused(paired, 'presentation disappeared')

    def test_equal_half_allowed(self):
        self.populate(self.live('chats'), 2)
        result = self.run_guard()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn(str(self.backup), result.stdout)
        self.assertIn('chats 2/4', result.stdout)

    def use_opaque_preferences(self):
        preferences = self.backup/'preferences'
        opaque_copy = preferences/'production-preferences.plist'
        (preferences/'nonsecret.plist').rename(opaque_copy)
        receipt_path = self.backup/'VERIFIED.json'
        receipt = json.loads(receipt_path.read_text())
        del receipt['allowlistedPreferenceSnapshot']
        receipt.update(opaquePreferenceBackup=True, preferenceValuesParsed=False)
        receipt_path.write_text(json.dumps(receipt))
        return opaque_copy

    def test_opaque_backup_still_checks_the_same_private_roots(self):
        self.use_opaque_preferences()
        result = self.run_guard()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn('chats 4/4', result.stdout)
        self.populate(self.live('chats'), 1)
        result = self.run_guard()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('chats shrank from 4 to 1 entries', result.stderr)

    def test_opaque_backup_requires_owned_regular_preference_copy(self):
        opaque_copy = self.use_opaque_preferences()
        replacement = self.base/'outside.plist'
        opaque_copy.rename(replacement)
        opaque_copy.symlink_to(replacement)
        result = self.run_guard()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('expected owned regular file: production-preferences.plist', result.stderr)

    def test_more_than_half_refused_before_swap(self):
        self.populate(self.live('chats'), 1)
        result = self.run_guard()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('chats', result.stderr)

    def test_missing_existing_root_refused(self):
        for child in self.live('projects').iterdir():
            child.unlink()
        self.live('projects').rmdir()
        result = self.run_guard()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('projects disappeared', result.stderr)

    def test_newest_verified_prior_and_reset_baseline(self):
        older = self.make_backup(320, '20261114T160120Z')
        for root in ROOTS:
            self.populate(older/root, 20)
        self.verify(older)
        self.assertEqual(self.run_guard().returncode, 0)
        self.assertIn(str(self.backup), self.run_guard().stdout)

    def test_missing_latest_receipt_does_not_fallback(self):
        older = self.make_backup(320, '20261114T160120Z')
        for root in ROOTS:
            self.populate(older/root, 4)
        self.verify(older)
        (self.backup/'VERIFIED.json').unlink()
        result = self.run_guard()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('VERIFIED.json', result.stderr)

    def test_ambiguous_newest_refused(self):
        self.make_backup(320, '20261114T200115Z')
        result = self.run_guard()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('ambiguous', result.stderr)

    def test_missing_newest_root_recorded_as_absent(self):
        for child in (self.backup/'projects').iterdir():
            child.unlink()
        (self.backup/'projects').rmdir()
        self.verify(self.backup, absent=('projects',))
        self.assertEqual(self.run_guard().returncode, 0)

    def test_required_root_cannot_be_declared_absent(self):
        for child in (self.backup/'chats').iterdir():
            child.unlink()
        (self.backup/'chats').rmdir()
        self.verify(self.backup, absent=('chats',))
        result = self.run_guard()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('absence inventory', result.stderr)

    def test_symlinked_parent_refused(self):
        support = self.home/'Library/Application Support/com.obsidian-raven.fusion.mac.dev'
        replacement = self.base/'outside'
        support.rename(replacement)
        support.symlink_to(replacement)
        result = self.run_guard()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('expected owned directory', result.stderr)

    def test_relative_home_refused(self):
        result = subprocess.run(['/usr/bin/python3', str(GUARD), '--home', 'relative',
                                 '--backups', str(self.backups), '--build', '322'],
                                text=True, capture_output=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('must be absolute', result.stderr)


if __name__ == '__main__':
    unittest.main()
