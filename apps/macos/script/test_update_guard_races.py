#!/usr/bin/env python3
"""Native guard/retention interruption probes. All filesystem work is synthetic.

Fault closures exist only with FUSION_UPDATER_FIXTURES; the shipped executable
has neither runtime fault selectors nor these closures.
"""
import json
from pathlib import Path
import subprocess
import tempfile
import unittest

import test_private_root_cardinality as guard_fixture

SCRIPT = Path(__file__).resolve().parent
PROBE = r'''
import Foundation
import Darwin
@main struct Probe {
    static func main() throws {
        let args = Array(CommandLine.arguments.dropFirst()), mode = args[0]
        if mode == "fingerprint" {
            let result = try PrivateRootGuard.fingerprint(args[1])
            print(result.1)
            exit(0)
        }
        if mode == "identity" {
            do {
                try GuardFS.directory(args[1]) { try InstallerRetention.removeTree($0, args[2], GuardIdentity(device: -1, inode: 0)) }
                exit(0)
            } catch { GuardFS.error(String(describing: error)); exit(1) }
        }
        let flags = Array(args.dropFirst())
        let parsed = try GuardFS.arguments(flags, values: ["--home", "--backups", "--build", "--paired-backup"], flags: ["--retire-legacy"])
        let home = parsed["--home"]!, backups = parsed["--backups"]!, paired = parsed["--paired-backup"]!, build = Int(parsed["--build"]!)!
        let support = PrivateRootGuard.livePath(home, "chats").guardParent
        if mode == "before" { PrivateRootGuard.fixtureBeforeRename = { throw GuardFailure("fixture interruption before rename") } }
        if mode == "after" { PrivateRootGuard.fixtureBeforeComplete = { throw GuardFailure("fixture interruption after rename") } }
        if mode == "collision" {
            PrivateRootGuard.fixtureBeforeRename = {
                let name = try GuardFS.names(support).first { $0.hasPrefix("chats-legacy-") }!
                try FileManager.default.createDirectory(atPath: paired.guardJoin(name), withIntermediateDirectories: false)
            }
        }
        if mode == "volume" {
            PrivateRootGuard.fixtureRetiredIdentity = { path, ids in
                path.hasPrefix(backups + "/") ? GuardIdentity(device: ids.device + 1, inode: ids.inode) : ids
            }
        }
        if mode == "receipt" {
            do {
                let proof = try PrivateRootGuard.verifyChatsRename(support, backups, build, paired)
                var changed = proof.receipt; changed["audit"] = "fixture-newer-receipt-" + UUID().uuidString
                let data = try JSONSerialization.data(withJSONObject: changed, options: [.sortedKeys])
                try data.write(to: URL(fileURLWithPath: paired.guardJoin("VERIFIED.json")))
                try PrivateRootGuard.recordProof(paired, proof.identity, proof.receipt, proof.proof)
                exit(0)
            } catch { GuardFS.error(String(describing: error)); exit(1) }
        }
        exit(try PrivateRootGuard.run(flags))
    }
}
'''


class NativeGuardRaces(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.compiler_temp = tempfile.TemporaryDirectory(prefix='fusion-guard-native-probe-')
        cls.addClassCleanup(cls.compiler_temp.cleanup)
        directory = Path(cls.compiler_temp.name)
        source = directory/'Probe.swift'
        source.write_text(PROBE)
        cls.probe = directory/'probe'
        subprocess.run(['swiftc', '-swift-version', '5', '-D', 'FUSION_UPDATER_FIXTURES',
                        str(SCRIPT/'update_helper/GuardSupport.swift'),
                        str(SCRIPT/'update_helper/PrivateRootGuard.swift'),
                        str(SCRIPT/'update_helper/PairedUpdateBackup.swift'),
                        str(SCRIPT/'update_helper/InstallerRetention.swift'), str(source),
                        '-o', str(cls.probe)], check=True, capture_output=True, text=True)

    def setUp(self):
        self.fixture = guard_fixture.GuardFixture()
        self.fixture.setUp()
        self.addCleanup(self.fixture.doCleanups)
        self.fixture.run_migrated_guard = lambda paired, retire=False, build=322: self.invoke('normal', paired, retire, build)

    def invoke(self, mode, paired, retire=False, build=322):
        f = self.fixture
        return subprocess.run([str(self.probe), mode, '--home', str(f.home), '--backups', str(f.backups),
                               '--build', str(build), '--paired-backup', str(paired)] +
                              (['--retire-legacy'] if retire else []), capture_output=True, text=True)

    def test_interrupted_before_and_after_rename_recovers(self):
        f = self.fixture
        retired, _, paired, _ = f.prepare_retirement()
        result = self.invoke('before', paired, True)
        self.assertEqual(result.returncode, 1, result.stderr)
        self.assertIn('fixture interruption before rename', result.stderr)
        self.assertTrue(retired.exists())
        self.assertIn('legacyChatsRetirementPending', json.loads((paired/'VERIFIED.json').read_text()))
        result = self.invoke('after', paired, True)
        self.assertEqual(result.returncode, 1, result.stderr)
        self.assertFalse(retired.exists())
        self.assertIn('legacyChatsRetirementPending', json.loads((paired/'VERIFIED.json').read_text()))
        result = self.invoke('normal', paired, True)
        self.assertEqual(result.returncode, 0, result.stderr)
        receipt = json.loads((paired/'VERIFIED.json').read_text())
        self.assertIn('legacyChatsRetired', receipt)
        self.assertNotIn('legacyChatsRetirementPending', receipt)

    def test_changed_backup_after_interruption_refuses(self):
        f = self.fixture
        retired, _, paired, _ = f.prepare_retirement()
        self.assertEqual(self.invoke('after', paired, True).returncode, 1)
        (paired/retired.name/'entry-0').write_bytes(b'changed fixture')
        result = self.invoke('normal', paired, True)
        self.assertEqual(result.returncode, 1)
        self.assertIn('retired legacy chats backup changed', result.stderr)
        self.assertIn('legacyChatsRetirementPending', json.loads((paired/'VERIFIED.json').read_text()))

    def test_exclusive_rename_preserves_late_collision(self):
        retired, _, paired, _ = self.fixture.prepare_retirement()
        result = self.invoke('collision', paired, True)
        self.assertEqual(result.returncode, 1)
        self.assertTrue(retired.exists())
        self.assertTrue((paired/retired.name).is_dir())
        self.assertEqual(list((paired/retired.name).iterdir()), [])
        self.assertIn('legacyChatsRetirementPending', json.loads((paired/'VERIFIED.json').read_text()))

    def test_other_volume_refuses_retired_source(self):
        _, _, current = self.fixture.retired_with_next_pair()
        result = self.invoke('volume', current, True, build=323)
        self.assertEqual(result.returncode, 1)
        self.assertIn('legacy chats tree is outside the backup volume', result.stderr)

    def test_changed_receipt_never_overwritten(self):
        _, _, paired = self.fixture.migrated_chats()
        for already_recorded in (False, True):
            with self.subTest(already_recorded=already_recorded):
                if already_recorded:
                    result = self.invoke('normal', paired)
                    self.assertEqual(result.returncode, 0, result.stderr)
                result = self.invoke('receipt', paired)
                self.assertEqual(result.returncode, 1)
                self.assertIn('current paired backup changed', result.stderr)
                self.assertTrue(json.loads((paired/'VERIFIED.json').read_text())['audit'].startswith('fixture-newer-receipt-'))

    def test_fingerprint_matches_python_for_unicode_and_escaping(self):
        root = self.fixture.base/'fingerprint'
        root.mkdir()
        for name in ('plain', 'quote"slash\\', 'line\nbreak', 'café', '𝄞', '\u007f', '\ue000'):
            (root/name).write_bytes(b'fixture bytes')
        nested = root/'nested'
        nested.mkdir()
        (nested/'child').write_bytes(b'child bytes')
        expected = self.fixture.load_guard().tree_fingerprint(root)[1]
        result = subprocess.run([str(self.probe), 'fingerprint', str(root)], capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.strip(), expected)

    def test_retention_wrong_identity_preserves_directory(self):
        root = self.fixture.base/'retention'
        root.mkdir()
        child = root/'owned'
        child.mkdir()
        (child/'fixture').write_text('fixture')
        result = subprocess.run([str(self.probe), 'identity', str(root), child.name], capture_output=True, text=True)
        self.assertEqual(result.returncode, 1)
        self.assertIn('retention directory identity changed', result.stderr)
        self.assertEqual((child/'fixture').read_text(), 'fixture')


if __name__ == '__main__':
    unittest.main()
